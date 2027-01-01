import { html, hx, page } from "tagline:html";
import { render } from "tagline:htmx";

const pages = [
    { id: "tenants", title: "Tenants", href: "/fn/_default/platform-tenants/" },
    {
        id: "payload-schemas",
        title: "Payload schemas",
        href: "/fn/_default/platform-payload-schemas/",
    },
    { id: "deployments", title: "Deployments", href: "/fn/_default/platform-deployments/" },
    { id: "cron-jobs", title: "Cron jobs", href: "/fn/_default/platform-cron-jobs/" },
    { id: "migrations", title: "Migrations", href: "/fn/_default/platform-migrations/" },
    {
        id: "station-certificates",
        title: "Basic Station",
        href: "/fn/_default/platform-station-certificates/",
    },
];

function sidebar(activeId, oob = false) {
    const oobAttribute = oob ? html` hx-swap-oob="true"` : "";
    return html`<nav
        id="sidebar-nav"
        ${oobAttribute}
        class="sidebar-nav mt-5 flex flex-col gap-1 px-2 py-4 lg:mt-8 lg:px-3"
    >
        <p class="sidebar-label mb-3 ml-3 text-xs font-semibold tracking-widest text-gray-400">
            PLATFORM
        </p>
        ${pages.map(
            (item) =>
                html`<a
                    href="${item.href}"
                    ${hx({ get: item.href, target: "#main-content", pushUrl: true })}
                    aria-label="${item.title}"
                    title="${item.title}"
                    class="nav-link group relative flex items-center gap-3 rounded-sm px-3 py-2.5 text-sm font-medium duration-300 ease-in-out ${item.id === activeId ? "active bg-gray-800 text-white" : "text-gray-300 hover:bg-gray-800 hover:text-white"}"
                    ${item.id === activeId ? html`aria-current="page"` : ""}
                    ><span
                        class="nav-icon flex size-5 shrink-0 items-center justify-center"
                        aria-hidden="true"
                        >${
                            item.id === "tenants"
                                ? html`<svg viewBox="0 0 24 24" fill="none">
                                      <path
                                          d="M4 20V6.8c0-.5.3-.9.8-1.1l6.5-2.4c.3-.1.6-.1.9 0l6.5 2.4c.5.2.8.6.8 1.1V20M2 20h20M8 9h2m4 0h2m-8 4h2m4 0h2m-6 7v-3h4v3"
                                          stroke="currentColor"
                                          stroke-width="1.7"
                                          stroke-linecap="round"
                                          stroke-linejoin="round"
                                      />
                                  </svg>`
                                : html`<svg viewBox="0 0 24 24" fill="none">
                                      <path
                                          d="M7 3h7l4 4v14H7a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2Z"
                                          stroke="currentColor"
                                          stroke-width="1.7"
                                          stroke-linejoin="round"
                                      />
                                      <path
                                          d="M14 3v5h5M9 13h6m-6 4h6"
                                          stroke="currentColor"
                                          stroke-width="1.7"
                                          stroke-linecap="round"
                                      />
                                  </svg>`
                        }</span
                    ><span class="nav-text">${item.title}</span></a
                >`,
        )}
    </nav>`;
}

export function renderPage(req, res, { title, activeId, content }) {
    // Platform admin Lambda versions share stable URLs. Always fetch the
    // current function HTML after a deployment instead of reusing a browser
    // cached document or HTMX fragment.
    res.set("Cache-Control", "no-store");
    const titleText = `${title} · Tagline platform`;
    const fragment = () => html`
        <title hx-swap-oob="true">${titleText}</title>
        <h1
            id="header-title"
            hx-swap-oob="true"
            class="min-w-0 truncate text-xl font-semibold text-gray-900"
        >
            ${title}
        </h1>
        ${sidebar(activeId, true)} ${content}
    `;

    return render(req, res, {
        fragment,
        page: () =>
            page(
                {
                    title: titleText,
                    htmx: true,
                    styles: ["/assets/tailadmin.css", "/assets/platform-admin.css"],
                    scripts: [
                        "/assets/platform-admin/shell.js",
                        "/assets/platform-admin/actions.js",
                        "/assets/platform-admin/deployments.js",
                        "/assets/platform-admin/station-certificates.js",
                    ],
                    bodyAttributes: { class: "bg-gray-50 font-outfit text-gray-900" },
                    head: html`<link rel="icon" href="/assets/favicon.ico" sizes="any" />`,
                },
                html`<div class="admin-shell flex h-screen overflow-hidden">
                    <button
                        id="sidebar-backdrop"
                        class="sidebar-backdrop"
                        aria-label="Close navigation"
                        hidden
                    ></button>
                    <aside
                        id="platform-sidebar"
                        class="sidebar fixed left-0 top-0 z-50 flex h-screen w-[18rem] -translate-x-full flex-col overflow-y-auto bg-gray-900 px-4 py-5 duration-300 ease-linear lg:static lg:translate-x-0"
                    >
                        <a
                            class="brand flex items-center gap-2 px-2 pb-7 text-white"
                            href="/fn/_default/platform-tenants/"
                        >
                            <img src="/assets/panda-64.png" width="36" height="36" alt="" />
                            <span class="brand-title text-xl font-bold">tagline</span>
                        </a>
                        ${sidebar(activeId)}
                    </aside>
                    <div
                        class="content-column relative flex min-w-0 flex-1 flex-col overflow-y-auto overflow-x-hidden"
                    >
                        <header
                            class="topbar sticky top-0 z-40 flex h-[4.75rem] w-full items-center justify-between bg-white px-4 shadow-sm md:px-6 2xl:px-11"
                        >
                            <div class="flex items-center gap-3">
                                <button
                                    id="sidebar-toggle"
                                    type="button"
                                    class="sidebar-toggle flex size-10 shrink-0 items-center justify-center rounded-md border border-gray-200 bg-white text-gray-700 shadow-sm hover:bg-gray-50"
                                    aria-label="Toggle sidebar"
                                    aria-controls="platform-sidebar"
                                    aria-expanded="true"
                                >
                                    <svg
                                        class="burger-icon size-5"
                                        viewBox="0 0 24 24"
                                        fill="none"
                                        aria-hidden="true"
                                    >
                                        <path
                                            d="M4 6h16M4 12h16M4 18h16"
                                            stroke="currentColor"
                                            stroke-width="2"
                                            stroke-linecap="round"
                                        />
                                    </svg>
                                </button>
                                <h1 id="header-title" class="text-xl font-semibold text-gray-900">
                                    ${title}
                                </h1>
                            </div>
                            <div class="flex items-center gap-3">
                                <span
                                    class="admin-pill rounded-full bg-brand-50 px-3 py-2 text-xs font-semibold text-brand-700"
                                    >_default · platform admin</span
                                >
                                <button
                                    id="logout"
                                    type="button"
                                    class="rounded-md border border-gray-200 bg-white px-3 py-2 text-xs font-semibold text-gray-700 hover:bg-gray-50"
                                >
                                    Sign out
                                </button>
                            </div>
                        </header>
                        <main
                            id="main-content"
                            class="main-content mx-auto w-full max-w-screen-2xl p-4 md:p-6 2xl:p-10"
                        >
                            ${content}
                        </main>
                    </div>
                </div>`,
            ),
    });
}
