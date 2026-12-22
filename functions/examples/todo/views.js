// The todos example's pages and fragments (see ../todo.js), with
// tagline:html; htmx requests swap the list (#todos) whole.
import { html, page, hx } from "tagline:html";
import { csrfField } from "tagline:htmx";
import { canWrite } from "./auth.js";

export const Layout = (req, title, body) =>
    page(
        {
            title,
            htmx: true,
            csrf: req.csrfToken,
            styles: [req.asset("todo/todo.css")],
        },
        body,
    );

export const Login = (req, { name = "", error } = {}) =>
    Layout(
        req,
        "Sign in · Todos",
        html` <main class="login">
            <h1>Todos</h1>
            <form method="post" action="${req.url("/login")}">
                ${csrfField(req)}
                <label
                    >Name
                    <input name="name" value="${name}" autocomplete="username" required autofocus
                /></label>
                <label
                    >Password
                    <input name="password" type="password" autocomplete="current-password" required
                /></label>
                ${error && html`<p class="error">${error}</p>`}
                <button>Sign in</button>
            </form>
        </main>`,
    );

const Todo = (req, todo, filter) => {
    const writable = canWrite(req);
    return html`<li class="${todo.done ? "done" : ""}">
        <input
            type="checkbox"
            aria-label="Done"
            ${todo.done ? html`checked` : ""}
            ${
                writable
                    ? hx({
                          post: req.url(`/todos/${todo.id}/toggle`),
                          vals: { filter },
                          target: "#todos",
                          swap: "outerHTML",
                      })
                    : html`disabled`
            }
        />
        <span class="text">${todo.text}</span>
        <small>${todo.by}</small>
        ${
            writable &&
            html`<button
                class="remove"
                aria-label="Remove"
                ${hx({
                    delete: req.url(`/todos/${todo.id}`),
                    vals: { filter },
                    target: "#todos",
                    swap: "outerHTML",
                    confirm: "Remove this todo?",
                })}
            >
                ×
            </button>`
        }
    </li>`;
};

const FilterLink = (req, name, label, current) =>
    html`<a
        href="${req.url(`/?filter=${name}`)}"
        class="${name === current ? "current" : ""}"
        ${hx({ get: req.url(`/?filter=${name}`), target: "#todos", swap: "outerHTML", pushUrl: true })}
        >${label}</a
    >`;

/** The list with its form and footer: every change answers with this, swapped whole. */
export const Todos = (req, { filter, todos: visible, counts }, { text = "", error } = {}) =>
    html`<section id="todos">
        ${
            canWrite(req) &&
            html`<form
                class="add"
                ${hx({ post: req.url("/todos"), vals: { filter }, target: "#todos", swap: "outerHTML" })}
            >
                <input
                    name="text"
                    value="${text}"
                    placeholder="What needs doing?"
                    maxlength="200"
                    aria-label="New todo"
                    autofocus
                />
                <button>Add</button>
                ${error && html`<p class="error">${error}</p>`}
            </form>`
        }
        ${
            visible.length
                ? html`<ul class="todos">
                      ${visible.map((todo) => Todo(req, todo, filter))}
                  </ul>`
                : html`<p class="empty">
                      ${filter === "all" ? "Nothing to do." : `No ${filter} todos.`}
                  </p>`
        }
        <footer>
            <span>${counts.active} left · ${counts.done} done</span>
            <nav>
                ${FilterLink(req, "all", "All", filter)}
                ${FilterLink(req, "active", "Active", filter)}
                ${FilterLink(req, "done", "Done", filter)}
            </nav>
            ${
                canWrite(req) &&
                counts.done > 0 &&
                html`<button
                    ${hx({
                        post: req.url("/todos/clear-done"),
                        vals: { filter },
                        target: "#todos",
                        swap: "outerHTML",
                        confirm: "Remove every done todo?",
                    })}
                >
                    Clear done
                </button>`
            }
        </footer>
    </section>`;

export const Home = (req, model) =>
    Layout(
        req,
        "Todos",
        html` <header>
                <h1>Todos</h1>
                <span>${req.user.name} <small>(${req.user.roles.join(", ")})</small></span>
                <form method="post" action="${req.url("/logout")}">
                    ${csrfField(req)}<button>Sign out</button>
                </form>
            </header>
            ${!canWrite(req) && html`<p class="notice">You can read this list but not change it.</p>`}
            <main>${Todos(req, model)}</main>`,
    );
