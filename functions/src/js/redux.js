// tagline:redux: the Redux pattern for functions, with state that lives in
// the tenant's database.
//
//   import { createSlice, createEntityStore } from "tagline:redux";
//
//   const order = createSlice({
//       name: "order",
//       initialState: { status: "draft", items: [] },
//       reducers: {
//           addItem(state, action) { state.items.push(action.payload); },
//           submit(state) { state.status = "submitted"; },
//       },
//   });
//   const orders = createEntityStore({ reducer: order.reducer, collection: "orders" });
//
//   const { state, version } = await orders.dispatch("o-1", order.actions.addItem({ sku: "a", qty: 2 }));
//
// The first half is Redux and Redux Toolkit as they are in the browser:
// createStore, combineReducers, applyMiddleware, compose, createAction,
// createReducer and createSlice. Case reducers may change the state they get
// (it is a copy) or return a new one. createMachine builds a reducer from a
// state chart, which refuses actions a state does not accept.
//
// The second half is for the backend, where a function keeps nothing between
// invocations: createEntityStore keeps one state per id in a document (or a
// KV value), and dispatch loads it, reduces, saves and publishes events in
// one transaction. Two invocations dispatching to the same id never lose an
// update.

import { db, kv, transaction } from "tagline:data";

// --- errors ---------------------------------------------------------------------

/**
 * A refused action or a failed precondition. `code` says which; `status` is
 * the HTTP status the tagline:http router answers with.
 */
export class ReduxError extends Error {
    constructor(code, message, details) {
        super(message);
        this.name = "ReduxError";
        this.code = code;
        this.status = code === "invalid-argument" ? 400 : 409;
        this.details = details;
    }
}

// --- helpers --------------------------------------------------------------------

export function isPlainObject(value) {
    if (typeof value !== "object" || value === null) return false;
    const proto = Object.getPrototypeOf(value);
    return proto === Object.prototype || proto === null;
}

// States are JSON: they are stored as JSON, so a JSON copy loses nothing that
// would survive storage.
function clone(value) {
    return value === undefined ? undefined : JSON.parse(JSON.stringify(value));
}

/**
 * Run `recipe` on a copy of `state`. The recipe may change the copy (and
 * return nothing) or return a new state, as with Immer in Redux Toolkit.
 */
export function produce(state, recipe, ...args) {
    const draft = typeof state === "object" && state !== null ? clone(state) : state;
    const result = recipe(draft, ...args);
    return result === undefined ? draft : result;
}

// --- Redux core -----------------------------------------------------------------

export const ActionTypes = Object.freeze({ INIT: "@@redux/INIT", REPLACE: "@@redux/REPLACE" });

/** A Redux store: getState, dispatch, subscribe, replaceReducer. */
export function createStore(reducer, preloadedState, enhancer) {
    if (typeof preloadedState === "function" && enhancer === undefined) {
        enhancer = preloadedState;
        preloadedState = undefined;
    }
    if (enhancer !== undefined) {
        if (typeof enhancer !== "function") throw new TypeError("the enhancer must be a function");
        return enhancer(createStore)(reducer, preloadedState);
    }
    if (typeof reducer !== "function") throw new TypeError("the reducer must be a function");
    let currentReducer = reducer;
    let state = preloadedState;
    let listeners = [];
    let dispatching = false;

    function getState() {
        if (dispatching) throw new Error("reducers may not call getState()");
        return state;
    }

    function subscribe(listener) {
        if (typeof listener !== "function") throw new TypeError("the listener must be a function");
        listeners = [...listeners, listener];
        return () => {
            listeners = listeners.filter((l) => l !== listener);
        };
    }

    function dispatch(action) {
        if (!isPlainObject(action)) throw new TypeError("actions must be plain objects; dispatch functions with the thunk middleware");
        if (typeof action.type !== "string") throw new TypeError("an action needs a string type");
        if (dispatching) throw new Error("reducers may not dispatch actions");
        dispatching = true;
        try {
            state = currentReducer(state, action);
        } finally {
            dispatching = false;
        }
        for (const listener of listeners) listener();
        return action;
    }

    function replaceReducer(next) {
        if (typeof next !== "function") throw new TypeError("the reducer must be a function");
        currentReducer = next;
        dispatch({ type: ActionTypes.REPLACE });
    }

    dispatch({ type: ActionTypes.INIT });
    return { getState, dispatch, subscribe, replaceReducer };
}

/** One reducer from an object of reducers, each owning its key of the state. */
export function combineReducers(reducers) {
    const keys = Object.keys(reducers).filter((key) => typeof reducers[key] === "function");
    for (const key of keys) {
        if (reducers[key](undefined, { type: ActionTypes.INIT }) === undefined) {
            throw new Error(`reducer "${key}" returned undefined for the initial state; return null for an empty state`);
        }
    }
    return function combination(state = {}, action) {
        let changed = false;
        const next = {};
        for (const key of keys) {
            const previous = state[key];
            const value = reducers[key](previous, action);
            if (value === undefined) throw new Error(`reducer "${key}" returned undefined for ${action.type}`);
            next[key] = value;
            changed = changed || value !== previous;
        }
        changed = changed || keys.length !== Object.keys(state).length;
        return changed ? next : state;
    };
}

export function compose(...functions) {
    if (functions.length === 0) return (value) => value;
    if (functions.length === 1) return functions[0];
    return functions.reduce((a, b) => (...args) => a(b(...args)));
}

/** A store enhancer that runs `middlewares` around dispatch. */
export function applyMiddleware(...middlewares) {
    return (createStoreFn) => (reducer, preloadedState) => {
        const store = createStoreFn(reducer, preloadedState);
        let dispatch = () => {
            throw new Error("middleware may not dispatch while it is being set up");
        };
        const api = { getState: store.getState, dispatch: (action, ...args) => dispatch(action, ...args) };
        dispatch = compose(...middlewares.map((middleware) => middleware(api)))(store.dispatch);
        return { ...store, dispatch };
    };
}

export function bindActionCreators(creators, dispatch) {
    if (typeof creators === "function") return (...args) => dispatch(creators(...args));
    const bound = {};
    for (const [key, creator] of Object.entries(creators)) {
        if (typeof creator === "function") bound[key] = (...args) => dispatch(creator(...args));
    }
    return bound;
}

/** Middleware that lets dispatch take a function `(dispatch, getState, extra)`. */
export function createThunk(extra) {
    return ({ dispatch, getState }) => (next) => (action) =>
        typeof action === "function" ? action(dispatch, getState, extra) : next(action);
}

export const thunk = createThunk();

// --- Redux Toolkit style --------------------------------------------------------

/**
 * An action creator: `createAction("order/pay")({ amount })` is
 * `{type: "order/pay", payload: {amount}}`. `prepare(...args)` returns
 * `{payload, meta?, error?}`.
 */
export function createAction(type, prepare) {
    function creator(...args) {
        if (prepare) {
            const prepared = prepare(...args);
            if (!prepared) throw new TypeError("prepare must return an object");
            return { type, payload: prepared.payload, ...("meta" in prepared && { meta: prepared.meta }), ...("error" in prepared && { error: prepared.error }) };
        }
        return args.length === 0 ? { type } : { type, payload: args[0] };
    }
    creator.type = type;
    creator.toString = () => type;
    creator.match = (action) => isPlainObject(action) && action.type === type;
    return creator;
}

function typeOf(typeOrCreator) {
    return typeof typeOrCreator === "string" ? typeOrCreator : typeOrCreator?.type;
}

function initialStateOf(initialState) {
    return typeof initialState === "function" ? initialState : () => clone(initialState);
}

/**
 * A reducer from case reducers. The second argument is a builder callback,
 * `(builder) => builder.addCase(type, reducer).addMatcher(match, reducer).addDefaultCase(reducer)`,
 * or an object from action type to case reducer.
 */
export function createReducer(initialState, cases) {
    const getInitialState = initialStateOf(initialState);
    const byType = new Map();
    const matchers = [];
    let defaultCase;
    const builder = {
        addCase(typeOrCreator, reducer) {
            const type = typeOf(typeOrCreator);
            if (!type) throw new TypeError("addCase needs an action type or creator");
            if (byType.has(type)) throw new Error(`addCase: ${type} already has a reducer`);
            byType.set(type, reducer);
            return builder;
        },
        addMatcher(match, reducer) {
            matchers.push([typeof match === "function" ? match : match.match, reducer]);
            return builder;
        },
        addDefaultCase(reducer) {
            defaultCase = reducer;
            return builder;
        },
    };
    if (typeof cases === "function") cases(builder);
    else for (const [type, reducer] of Object.entries(cases ?? {})) builder.addCase(type, reducer);

    function reducer(state = getInitialState(), action) {
        const caseReducers = [byType.get(action.type), ...matchers.filter(([match]) => match(action)).map(([, r]) => r)].filter(Boolean);
        if (caseReducers.length === 0 && defaultCase) caseReducers.push(defaultCase);
        return caseReducers.reduce((current, caseReducer) => produce(current, caseReducer, action), state);
    }
    reducer.getInitialState = getInitialState;
    return reducer;
}

/**
 * A slice: `{name, reducer, actions, caseReducers, getInitialState}`. Each
 * key of `reducers` becomes an action `${name}/${key}`; a value may be a case
 * reducer or `{reducer, prepare}`. `extraReducers(builder)` handles actions
 * from elsewhere.
 */
export function createSlice({ name, initialState, reducers = {}, extraReducers }) {
    if (!name) throw new TypeError("createSlice needs a name");
    const actions = {};
    const caseReducers = {};
    for (const [key, definition] of Object.entries(reducers)) {
        const caseReducer = typeof definition === "function" ? definition : definition.reducer;
        const prepare = typeof definition === "function" ? undefined : definition.prepare;
        caseReducers[key] = caseReducer;
        actions[key] = createAction(`${name}/${key}`, prepare);
    }
    const reducer = createReducer(initialState, (builder) => {
        for (const [key, caseReducer] of Object.entries(caseReducers)) builder.addCase(actions[key], caseReducer);
        extraReducers?.(builder);
    });
    return { name, reducer, actions, caseReducers, getInitialState: reducer.getInitialState };
}

/** `isAnyOf(a, b)(action)`: the action matches one of the creators or types. */
export function isAnyOf(...matchers) {
    return (action) =>
        matchers.some((m) => {
            if (typeof m?.match === "function") return m.match(action);
            if (typeof m === "function") return m(action);
            return action?.type === m;
        });
}

// --- state machines -------------------------------------------------------------

/**
 * A reducer for a state chart. Its state is `{value, context}`: `value` is
 * the name of the current state, `context` the data that goes with it.
 *
 *   const machine = createMachine({
 *       initial: "draft",
 *       context: { items: [] },
 *       states: {
 *           draft: { on: {
 *               "order/addItem": { update: (ctx, action) => { ctx.items.push(action.payload); } },
 *               "order/submit": { target: "submitted", guard: (ctx) => ctx.items.length > 0 },
 *           } },
 *           submitted: { on: { "order/pay": "paid", "order/cancel": "cancelled" } },
 *           paid: { final: true },
 *           cancelled: { final: true },
 *       },
 *   });
 *
 * A transition is a target state name, or `{target?, guard?, update?}`, or a
 * list of those (the first whose guard passes is taken). `update` changes a
 * copy of the context, or returns a new one. An action the machine knows,
 * sent in a state that does not accept it, throws a ReduxError with code
 * `invalid-transition` (`guard-rejected` when every guard refused);
 * `strict: false` ignores it instead. Actions the machine does not know at
 * all are ignored, so it combines with other reducers.
 */
export function createMachine({ initial, context = {}, states, strict = true }) {
    if (!states || !(initial in states)) throw new TypeError("createMachine needs states, and an initial state among them");
    const known = new Set();
    for (const [name, definition] of Object.entries(states)) {
        for (const [event, transition] of Object.entries(definition?.on ?? {})) {
            known.add(event);
            for (const option of [].concat(transition)) {
                const target = typeof option === "string" ? option : option?.target;
                if (target !== undefined && !(target in states)) throw new TypeError(`state ${name}: ${event} targets unknown state ${target}`);
            }
        }
    }
    const getContext = initialStateOf(context);
    const getInitialState = () => ({ value: initial, context: getContext() });

    function choose(state, action) {
        const transition = states[state.value]?.on?.[action.type];
        if (transition === undefined) return { refused: "invalid-transition" };
        for (const option of [].concat(transition)) {
            const spec = typeof option === "string" ? { target: option } : option;
            if (!spec.guard || spec.guard(state.context, action, state)) return { spec };
        }
        return { refused: "guard-rejected" };
    }

    function reducer(state = getInitialState(), action) {
        if (!known.has(action.type)) return state;
        const { spec, refused } = choose(state, action);
        if (refused) {
            if (!strict) return state;
            const message = refused === "invalid-transition" ? `${action.type} is not allowed in state ${state.value}` : `${action.type} was refused in state ${state.value}`;
            throw new ReduxError(refused, message, { state: state.value, action: action.type, allowed: allowed(state) });
        }
        const nextContext = spec.update ? produce(state.context, spec.update, action, state) : state.context;
        const value = spec.target ?? state.value;
        if (value === state.value && nextContext === state.context) return state;
        return { value, context: nextContext };
    }

    /** The action types the state accepts (guards not checked). */
    function allowed(state) {
        return Object.keys(states[state.value]?.on ?? {});
    }

    reducer.getInitialState = getInitialState;
    reducer.allowed = allowed;
    reducer.can = (state, action) => (typeof action === "string" || typeof action === "function" ? allowed(state).includes(typeOf(action)) : !choose(state, action).refused);
    reducer.done = (state) => states[state.value]?.final === true;
    return reducer;
}

// --- entity stores ----------------------------------------------------------------

/**
 * One reducer, many states, by id, kept in a document collection
 * (`collection`, queryable and with change triggers; the state must be an
 * object) or in KV (`kvPrefix`, any JSON state).
 *
 * Options:
 * - `middleware`: synchronous Redux middleware run on every dispatch;
 * - `publish`: an outbox destination for an event per changed action, of
 *   type `eventType(action)` (the action type by default) and payload
 *   `{id, action, state, previous, version}`; or a function of that event
 *   returning a list of `{destination, type, payload}`.
 *
 * Methods (all async):
 * - `get(id)`: the state; the initial state when the id has none;
 * - `load(id)`: `{state, version, exists}`;
 * - `dispatch(id, action | actions, {expectedVersion})`: applies the actions
 *   in one transaction and returns `{id, state, previous, version, changed,
 *   created}`. When a reducer throws, nothing is saved or published.
 *   `expectedVersion` refuses with code `conflict` when the state changed
 *   since the caller read it;
 * - `remove(id)`: deletes the state; true when there was one.
 */
export function createEntityStore({ reducer, collection, kvPrefix, middleware = [], publish, eventType = (action) => action.type }) {
    if (typeof reducer !== "function") throw new TypeError("createEntityStore needs a reducer");
    if ((collection === undefined) === (kvPrefix === undefined)) throw new TypeError("createEntityStore needs a collection or a kvPrefix");
    const initial = () => reducer(undefined, { type: ActionTypes.INIT });
    const key = (id) => `${kvPrefix}${id}`;

    function checkId(id) {
        if (typeof id !== "string" || id.length === 0) throw new ReduxError("invalid-argument", "an entity id must be a non-empty string");
    }

    function fromDocument(document) {
        return document ? { state: document.data, version: document.version, exists: true } : { state: initial(), version: 0, exists: false };
    }

    function fromKv(stored) {
        return stored ? { state: stored.state, version: stored.version, exists: true } : { state: initial(), version: 0, exists: false };
    }

    async function load(id) {
        checkId(id);
        return collection !== undefined ? fromDocument(await db.get(collection, id)) : fromKv(await kv.get(key(id)));
    }

    function save(tx, id, state, loaded) {
        if (collection !== undefined) {
            if (!isPlainObject(state)) throw new ReduxError("invalid-argument", "a state kept in a collection must be an object; use kvPrefix for other states");
            const written = loaded.exists ? tx.db.set(collection, id, state, { version: loaded.version }) : tx.db.create(collection, id, state);
            return written.version;
        }
        const version = loaded.version + 1;
        tx.put(key(id), { state, version });
        return version;
    }

    function events(event) {
        if (!publish) return [];
        if (typeof publish === "function") return publish(event) ?? [];
        return [{ destination: publish, type: eventType(event.action), payload: event }];
    }

    async function dispatch(id, actions, options = {}) {
        checkId(id);
        const list = Array.isArray(actions) ? actions : [actions];
        if (list.length === 0) throw new ReduxError("invalid-argument", "dispatch needs at least one action");
        return transaction((tx) => {
            const loaded = collection !== undefined ? fromDocument(tx.db.get(collection, id)) : fromKv(tx.get(key(id)));
            if (options.expectedVersion !== undefined && options.expectedVersion !== loaded.version) {
                throw new ReduxError("conflict", `${id} is at version ${loaded.version}, not ${options.expectedVersion}`, { version: loaded.version });
            }
            const store = createStore(reducer, loaded.state, middleware.length ? applyMiddleware(...middleware) : undefined);
            const previous = store.getState();
            const steps = [];
            for (const action of list) {
                const before = store.getState();
                store.dispatch(action);
                steps.push({ action, before, after: store.getState() });
            }
            const state = store.getState();
            const changed = JSON.stringify(state) !== JSON.stringify(previous);
            const version = changed ? save(tx, id, state, loaded) : loaded.version;
            if (changed) {
                for (const step of steps) {
                    if (JSON.stringify(step.after) === JSON.stringify(step.before)) continue;
                    for (const event of events({ id, action: step.action, state: step.after, previous: step.before, version })) {
                        tx.publish(event.destination, event.type, event.payload);
                    }
                }
            }
            return { id, state, previous, version, changed, created: changed && !loaded.exists };
        });
    }

    async function remove(id) {
        checkId(id);
        if (collection !== undefined) return db.delete(collection, id);
        const existed = (await kv.get(key(id))) !== null;
        await kv.delete(key(id));
        return existed;
    }

    return Object.freeze({
        get: async (id) => (await load(id)).state,
        load,
        dispatch,
        remove,
        reducer,
    });
}
