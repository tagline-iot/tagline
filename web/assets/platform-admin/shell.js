"use strict";

const shell = document.querySelector(".admin-shell");
const sidebarToggle = document.querySelector("#sidebar-toggle");
const sidebarBackdrop = document.querySelector("#sidebar-backdrop");

function syncSidebarState() {
    if (!shell || !sidebarToggle) return;
    const desktop = window.matchMedia("(min-width: 1024px)").matches;
    const expanded = desktop
        ? !shell.classList.contains("sidebar-collapsed")
        : shell.classList.contains("sidebar-open");
    sidebarToggle.setAttribute("aria-expanded", String(expanded));
    if (sidebarBackdrop) sidebarBackdrop.hidden = desktop || !expanded;
}

function closeMobileSidebar() {
    if (!shell || window.matchMedia("(min-width: 1024px)").matches) return;
    shell.classList.remove("sidebar-open");
    syncSidebarState();
}

if (shell && sidebarToggle) {
    sidebarToggle.addEventListener("click", () => {
        shell.classList.toggle(
            window.matchMedia("(min-width: 1024px)").matches ? "sidebar-collapsed" : "sidebar-open",
        );
        syncSidebarState();
    });
    sidebarBackdrop?.addEventListener("click", closeMobileSidebar);
    document.addEventListener("keydown", (event) => {
        if (event.key === "Escape") closeMobileSidebar();
    });
    document.addEventListener("click", (event) => {
        const target = event.target;
        if (target.closest(".nav-link")) closeMobileSidebar();
        if (target.closest(".tenant")) {
            shell.classList.remove("sidebar-collapsed", "sidebar-open");
            syncSidebarState();
        }
    });
    window.addEventListener("resize", syncSidebarState);
    syncSidebarState();
}

document.querySelector("#logout")?.addEventListener("click", async (event) => {
    const button = event.currentTarget;
    button.disabled = true;
    button.textContent = "Signing out…";
    try {
        await fetch("/api/auth/logout", { method: "POST", credentials: "same-origin" });
    } finally {
        window.location.replace("/login");
    }
});
