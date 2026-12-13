# tagline:redux

<!-- docs-nav:start -->
[Docs](../README.md) · [All contents](../CONTENTS.md) · [Section index](README.md)

<details>
<summary>On this page</summary>

- [Redux and Redux Toolkit](#redux-and-redux-toolkit)
- [State machines](#state-machines)
- [Entity stores](#entity-stores)
- [Errors](#errors)

</details>
<!-- docs-nav:end -->

`tagline:redux` brings the Redux pattern to functions. You describe state
changes as actions and reducers, just as with Redux and Redux Toolkit in
the browser. On the backend, the state of each entity, such as an order or
a device, is kept in the tenant's database between invocations.

```js
import { createSlice, createEntityStore } from "tagline:redux";

const cart = createSlice({
    name: "cart",
    initialState: { items: [], total: 0 },
    reducers: {
        add(state, action) {
            state.items.push(action.payload);
            state.total += action.payload.price;
        },
        clear: () => ({ items: [], total: 0 }),
    },
});

const carts = createEntityStore({ reducer: cart.reducer, collection: "carts" });

export async function handler(event) {
    const { state, version } = await carts.dispatch(event.cartId, cart.actions.add({ sku: "a", price: 5 }));
    return { state, version };
}
```

A complete example, an order workflow behind an HTTP API, is
[functions/examples/workflow.js](../../functions/examples/workflow.js).
`functions/examples/deploy.sh redux` deploys it.

## Redux and Redux Toolkit

These work as in Redux 5 and Redux Toolkit 2, and need no database:

| Export | Does |
|---|---|
| `createStore(reducer, preloadedState?, enhancer?)` | A store with `getState`, `dispatch`, `subscribe` and `replaceReducer` |
| `combineReducers(reducers)` | One reducer from an object of reducers; the state stays the same object when nothing changed |
| `applyMiddleware(...middleware)`, `compose(...fns)` | Middleware `(api) => (next) => (action) => ...` |
| `thunk`, `createThunk(extra)` | Lets `dispatch` take a function `(dispatch, getState, extra)` |
| `bindActionCreators(creators, dispatch)` | As in Redux |
| `createAction(type, prepare?)` | An action creator with `.type` and `.match(action)` |
| `createReducer(initialState, builder \| cases)` | `builder.addCase(...)`, `.addMatcher(...)` and `.addDefaultCase(...)`, or an object from type to case reducer |
| `createSlice({name, initialState, reducers, extraReducers})` | `{name, reducer, actions, caseReducers, getInitialState}`. Actions are typed `name/key`, and a reducer may be `{reducer, prepare}` |
| `isAnyOf(...creators)` | A matcher for `addMatcher` |
| `produce(state, recipe)` | What case reducers run under |

Case reducers may change the state they receive, or return a new state, as
with Immer in Redux Toolkit. The state they receive is a JSON copy, not an
Immer draft, so states must be JSON: plain objects, arrays, strings,
numbers, booleans and null. A `Date` becomes a string, and `undefined`
fields disappear. Stored state must be JSON in any case.

## State machines

`createMachine` builds a reducer from a state chart. Its state is
`{value, context}`: `value` names the current state, and `context` holds
the data. A state accepts only the actions listed in its `on`:

```js
const order = createMachine({
    initial: "draft",
    context: { items: [] },
    states: {
        draft: { on: {
            "order/add": { update: (ctx, action) => { ctx.items.push(action.payload); } },
            "order/submit": { target: "submitted", guard: (ctx) => ctx.items.length > 0 },
            "order/cancel": "cancelled",
        } },
        submitted: { on: { "order/pay": "paid", "order/cancel": "cancelled" } },
        paid: { final: true },
        cancelled: { final: true },
    },
});
```

- **Transitions:** a transition is a target state's name; or
  `{target?, guard?, update?}`; or a list of those, where the first whose
  guard passes is taken. Without a `target`, the state stays and only
  `update` runs.
- **Updates:** `update(context, action, state)` changes a copy of the
  context, or returns a new one. `guard(context, action, state)` returns
  true to allow the transition.
- **Refused actions:** an action the machine knows, sent in a state that
  does not accept it, throws a `ReduxError`. Its code is
  `invalid-transition`, or `guard-rejected` when every guard refused. With
  `strict: false`, such actions are ignored instead.
- **Unknown actions:** actions the machine doesn't know at all are ignored,
  so a machine combines with other reducers.
- **Helpers:** `order.allowed(state)` lists the action types the state
  accepts, `order.can(state, action)` checks one (guards included when
  given an action object), and `order.done(state)` is true in a `final`
  state.

## Entity stores

A function keeps nothing between invocations. `createEntityStore` keeps one
state per id instead, in a document collection or in KV:

```js
const orders = createEntityStore({
    reducer: order,                  // any reducer: a slice's, a machine, combineReducers(...)
    collection: "orders",            // or kvPrefix: "order/"
    publish: "stream:orders",        // optional: an event per change
});
```

| Method | Returns |
|---|---|
| `dispatch(id, action \| actions, {expectedVersion?})` | `{id, state, previous, version, changed, created}` |
| `get(id)` | The state, or the reducer's initial state when the id has none |
| `load(id)` | `{state, version, exists}`; the version is 0 when it doesn't exist |
| `remove(id)` | `true` when there was a state to delete |

`dispatch` runs in one transaction. It loads the state, runs the actions
through the reducer, and saves the result. It then publishes an event for
each action that changed the state. Concurrent dispatches to the same id
from different invocations run one after the other, so no update is lost.
If a reducer throws, for example on a refused transition, nothing is saved
or published, including earlier actions in the same list. When nothing
changed, nothing is written and the version stays the same.

- **`collection`:** the state is the document, so it must be an object. You
  can query it with `db.query`, and document triggers react to its changes.
  The version is the document's version. The function needs a `documents`
  grant for the collection.
- **`kvPrefix`:** the state may be any JSON, stored as `{state, version}`
  under the prefix plus the id. The function needs `--kv rw`.
- **`expectedVersion`:** refuses with code `conflict` unless the state is at
  that version. Use it with `If-Match` and `ETag`, so a client acts on the
  state it saw.
- **`middleware`:** Redux middleware run on every dispatch. It must be
  synchronous, because the transaction cannot wait on a Promise.
- **`publish`:** an outbox destination, which needs a `--publish` grant.
  Each event's type is `eventType(action)`, the action type by default. Its
  payload is `{id, action, state, previous, version}`. `publish` may instead
  be a function of that payload returning `[{destination, type, payload}]`.
  Stream channels accept only some event types, so map action types such as
  `order/pay` with `eventType` or a function.

## Errors

`ReduxError` has a `code` and a `status`, and the `tagline:http` router
answers with that status:

| `code` | `status` | When |
|---|---|---|
| `invalid-transition` | 409 | The current state does not accept the action |
| `guard-rejected` | 409 | Every guard for the action returned false |
| `conflict` | 409 | `expectedVersion` did not match |
| `invalid-argument` | 400 | An empty id, no actions, or a non-object state for a collection |

`details` has the state, the action and the actions the state accepts for
transitions, and the current version for conflicts.
