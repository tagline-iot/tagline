"use strict";

const form = document.querySelector("#login-form");
const error = document.querySelector("#login-error");
const button = document.querySelector("#login-submit");

function destination() {
    const requested = new URLSearchParams(window.location.search).get("next");
    if (requested === "/fn/_default" || requested?.startsWith("/fn/_default/")) return requested;
    return "/fn/_default";
}

async function jsonRequest(url, options = {}) {
    const response = await fetch(url, { credentials: "same-origin", ...options });
    const result = await response.json().catch(() => ({}));
    return { response, result };
}

async function redirectIfSignedIn() {
    try {
        const { response, result } = await jsonRequest("/api/auth/session");
        if (response.ok && result.authenticated) window.location.replace(destination());
    } catch {
        // The form remains available when the session check cannot complete.
    }
}

form.addEventListener("submit", async (event) => {
    event.preventDefault();
    error.hidden = true;
    button.disabled = true;
    button.textContent = "Signing in…";
    const fields = new FormData(form);
    try {
        const { response, result } = await jsonRequest("/api/auth/login", {
            method: "POST",
            headers: { "content-type": "application/json" },
            body: JSON.stringify({
                username: fields.get("username"),
                password: fields.get("password"),
            }),
        });
        if (!response.ok || !result.authenticated)
            throw new Error(result.message || "Sign in failed.");
        form.elements.password.value = "";
        window.location.replace(destination());
    } catch (reason) {
        error.textContent = reason.message || "Could not reach the platform. Try again.";
        error.hidden = false;
        button.disabled = false;
        button.textContent = "Sign in";
    }
});

redirectIfSignedIn();
