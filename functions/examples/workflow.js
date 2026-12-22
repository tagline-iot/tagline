// An order workflow on the Redux pattern: a state machine decides which
// actions each order accepts, and an entity store keeps every order's state
// in the orders collection, saving and publishing in one transaction.
//
//   tagline-fn deploy acme workflow functions/examples/workflow.js --request --public \
//       --documents workflow_orders=rw --publish stream:orders
//
// Then:
//   POST /fn/acme/workflow/orders/o-1/actions  {"type": "order/addItem", "payload": {"sku": "a", "qty": 2}}
//   POST /fn/acme/workflow/orders/o-1/actions  {"type": "order/submit"}
//   GET  /fn/acme/workflow/orders/o-1           the state, its version and the actions it accepts now
//   POST /fn/acme/workflow/orders/o-1/actions  {"type": "order/addItem", ...}   409: not allowed once submitted
import { Router, HttpError } from "tagline:http";
import { createMachine, createEntityStore, createAction } from "tagline:redux";

export const actions = {
    addItem: createAction("order/addItem"),
    removeItem: createAction("order/removeItem"),
    submit: createAction("order/submit"),
    pay: createAction("order/pay"),
    ship: createAction("order/ship"),
    cancel: createAction("order/cancel"),
};

const order = createMachine({
    initial: "draft",
    context: { items: [], paid: 0 },
    states: {
        draft: {
            on: {
                [actions.addItem.type]: {
                    guard: (ctx, action) =>
                        typeof action.payload?.sku === "string" && action.payload.qty > 0,
                    update: (ctx, action) => {
                        const line = ctx.items.find((item) => item.sku === action.payload.sku);
                        if (line) line.qty += action.payload.qty;
                        else ctx.items.push({ sku: action.payload.sku, qty: action.payload.qty });
                    },
                },
                [actions.removeItem.type]: {
                    update: (ctx, action) => ({
                        ...ctx,
                        items: ctx.items.filter((item) => item.sku !== action.payload?.sku),
                    }),
                },
                [actions.submit.type]: {
                    target: "submitted",
                    guard: (ctx) => ctx.items.length > 0,
                },
                [actions.cancel.type]: "cancelled",
            },
        },
        submitted: {
            on: {
                [actions.pay.type]: {
                    target: "paid",
                    guard: (ctx, action) => action.payload?.amount > 0,
                    update: (ctx, action) => {
                        ctx.paid = action.payload.amount;
                    },
                },
                [actions.cancel.type]: "cancelled",
            },
        },
        paid: { on: { [actions.ship.type]: "shipped" } },
        shipped: { final: true },
        cancelled: { final: true },
    },
});

// Each change is published to the orders stream: watch it with
// GET /stream/acme/orders, or trigger other functions from the outbox.
const orders = createEntityStore({
    reducer: order,
    collection: "workflow_orders",
    publish: (event) => [
        {
            destination: "stream:orders",
            type: "order",
            payload: {
                id: event.id,
                action: event.action.type,
                state: event.state.value,
                version: event.version,
            },
        },
    ],
});

const app = new Router();

app.get("/orders/:id", async (req) => {
    const { state, version, exists } = await orders.load(req.params.id);
    if (!exists) throw new HttpError(404, "no such order");
    return {
        id: req.params.id,
        version,
        state,
        accepts: order.allowed(state),
        done: order.done(state),
    };
});

// The client sends actions; the machine decides. A refused action answers
// 409 with the actions the order accepts. If-Match: <version> makes the
// action apply only to the version the client saw.
app.post("/orders/:id/actions", async (req, res) => {
    const action = req.body;
    if (
        typeof action?.type !== "string" ||
        !Object.values(actions).some((creator) => creator.type === action.type)
    ) {
        throw new HttpError(400, "expected {type, payload?} with an order action", {
            types: Object.values(actions).map((creator) => creator.type),
        });
    }
    const ifMatch = req.get("if-match");
    const result = await orders.dispatch(
        req.params.id,
        { type: action.type, payload: action.payload },
        { expectedVersion: ifMatch === undefined ? undefined : Number(ifMatch) },
    );
    res.status(result.created ? 201 : 200)
        .set("etag", String(result.version))
        .json({
            id: result.id,
            version: result.version,
            state: result.state,
            accepts: order.allowed(result.state),
        });
});

app.use((err, req, res, next) => {
    // Refused transitions and version conflicts carry status 409 and details.
    if (err?.name === "ReduxError")
        return res
            .status(err.status)
            .json({ error: err.message, code: err.code, details: err.details });
    return next(err);
});

export const handler = app.handler();
