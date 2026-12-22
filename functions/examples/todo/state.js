// The todos example's list (see ../todo.js): a tagline:redux slice, saved by
// an entity store in the todo_lists collection, and what the page shows of it.
import { createSlice, createEntityStore } from "tagline:redux";
import { randomUUID } from "tagline:crypto";
import _ from "tagline:underscore";

const todos = createSlice({
    name: "todos",
    initialState: { items: [] },
    reducers: {
        added: {
            reducer(state, { payload }) {
                state.items.push(payload);
            },
            prepare: (text, by) => ({
                payload: { id: randomUUID(), text, done: false, by, createdAt: Date.now() },
            }),
        },
        toggled(state, { payload: id }) {
            const item = state.items.find((todo) => todo.id === id);
            if (item) item.done = !item.done;
        },
        removed(state, { payload: id }) {
            state.items = state.items.filter((todo) => todo.id !== id);
        },
        doneCleared(state) {
            state.items = state.items.filter((todo) => !todo.done);
        },
    },
});

export const { added, toggled, removed, doneCleared } = todos.actions;
export const lists = createEntityStore({ reducer: todos.reducer, collection: "todo_lists" });
export const LIST = "shared";
export const MAX_TODOS = 500;

const FILTERS = { all: () => true, active: (todo) => !todo.done, done: (todo) => todo.done };

/** The filter a request asks for; anything unknown is "all". */
export const filterOf = (req) => {
    const filter = req.body?.filter ?? req.query.filter;
    return _.has(FILTERS, filter) ? filter : "all";
};

/** What the page shows: the todos that pass the filter, oldest first, and the counts. */
export function view(state, filter) {
    return {
        filter,
        todos: _.chain(state.items).filter(FILTERS[filter]).sortBy("createdAt").value(),
        counts: _.defaults(
            _.countBy(state.items, (todo) => (todo.done ? "done" : "active")),
            { active: 0, done: 0 },
        ),
    };
}
