// What the browser does by itself between two answers of the server: count
// stores and clocks on, and clear old messages away. It keeps no state: each
// number is worked out from the attributes the server wrote.
//
//   data-amount, data-rate, data-limit   a store: now, per hour, and its limit
//   data-store                           which resource that store holds
//   data-needs                           a price or button: what the stores must hold
//   data-loyalty, data-since, data-gain  a loyalty: then, when, and per hour since
//   data-until                           a countdown, ms since the epoch
//   data-from, data-to                   a progress bar
// Defined once: htmx may run this file again when it restores a page.
var game = window.game ?? {
    // The server's clock minus this computer's.
    skew: 0,

    show: (value) => String(Math.floor(value)).replace(/\B(?=(\d{3})+(?!\d))/g, ","),

    left(ms) {
        let seconds = Math.max(0, Math.ceil(ms / 1000));
        const parts = [];
        for (const [unit, size] of [
            ["d", 86400],
            ["h", 3600],
            ["m", 60],
            ["s", 1],
        ]) {
            const count = Math.floor(seconds / size);
            seconds -= count * size;
            if (count > 0) parts.push(count + unit);
        }
        return parts.slice(0, 2).join(" ") || "0s";
    },

    tick() {
        const now = Date.now() + game.skew;
        const stores = {};
        for (const store of document.querySelectorAll("[data-amount]")) {
            // Counted from when this element was first seen.
            store.since ??= now;
            const { amount, rate, limit } = store.dataset;
            const have = Number(amount);
            const made = (Number(rate) * (now - store.since)) / 3_600_000;
            const next =
                made < 0
                    ? Math.max(0, have + made)
                    : Math.max(have, Math.min(Number(limit), have + made));
            stores[store.dataset.store] = next;
            const full = Number(rate) > 0 && next >= Number(limit);
            store.parentElement.classList.toggle("full", full);
            const text = game.show(next);
            if (store.textContent.trim() !== text) store.textContent = text;
        }
        // Nothing is sent when a store has filled far enough, so what was too
        // dear when the server wrote it is allowed here, and the reverse.
        for (const item of document.querySelectorAll("[data-needs]")) {
            const short = Object.entries(JSON.parse(item.dataset.needs)).some(
                ([name, amount]) => stores[name] < amount,
            );
            if (item.matches("button")) item.disabled = short;
            else item.classList.toggle("short", short);
        }
        for (const mark of document.querySelectorAll("[data-loyalty]")) {
            const { loyalty, since, gain } = mark.dataset;
            const gained = (Number(gain) * Math.max(0, now - since)) / 3_600_000;
            const text = String(Math.floor(Math.min(100, Number(loyalty) + gained)));
            if (mark.textContent !== text) mark.textContent = text;
        }
        for (const clock of document.querySelectorAll("[data-until]")) {
            clock.textContent = game.left(clock.dataset.until - now);
            // The event that replaces a finished clock may have been sent
            // before this page was connected: ask for the part again.
            clock.next ??= Number(clock.dataset.until) + 3000;
            if (now < clock.next) continue;
            clock.next = now + 5000;
            clock.dispatchEvent(new CustomEvent("late", { bubbles: true }));
        }
        for (const bar of document.querySelectorAll("[data-from]")) {
            const { from, to } = bar.dataset;
            const share = Math.min(1, Math.max(0, (now - from) / Math.max(1, to - from)));
            bar.firstElementChild.style.width = `${share * 100}%`;
        }
        for (const clock of document.querySelectorAll("[data-clock]")) {
            if (clock.local) continue;
            clock.local = true;
            clock.textContent = new Date(Number(clock.dataset.clock)).toLocaleTimeString([], {
                hour: "2-digit",
                minute: "2-digit",
            });
        }
        for (const old of document.querySelectorAll(".log > li:nth-child(n + 201)")) old.remove();
        for (const toast of document.querySelectorAll("#toasts > li")) {
            toast.until ??= now + 9000;
            if (toast.until < now) toast.remove();
        }
    },

    // An event that shows nothing new: a chat message that is on the page
    // already, or a note about one from the conversation in front.
    seen(event) {
        const { data = "" } = event.detail;
        const id = /\bid="(msg-[^"]+)"/.exec(data)?.[1];
        const from = /\bdata-chat="([^"]+)"/.exec(data)?.[1];
        if (
            (id && document.getElementById(id)) ||
            (from && document.querySelector(`.log[data-with="${from}"]`))
        )
            event.preventDefault();
    },

    // The server had no room for a request (503), or is being restarted. What
    // reloads itself tries again a little later; an order is the player's to
    // repeat, and they have to know.
    refused({ detail: { elt, requestConfig, xhr } }) {
        if (xhr.status !== 0 && xhr.status !== 503) return;
        if (elt.classList.contains("live")) {
            const event = new CustomEvent("late", { bubbles: true });
            setTimeout(() => elt.dispatchEvent(event), 1000 + Math.random() * 1000);
        } else if (requestConfig.verb !== "get") {
            const toast = document.createElement("li");
            toast.className = "toast alarm";
            toast.textContent = "The order did not get through. Please give it again.";
            document.querySelector("#toasts")?.prepend(toast);
        }
    },

    // A live part hears nothing between its question and the moment the answer
    // stands in its place: an event then reaches the old element alone, and
    // the answer may be older than the event. What replaces it asks again.
    asks({ detail: { elt } }) {
        if (!elt.classList.contains("live")) return;
        elt.hears ??= ({ target }) => {
            if (target === elt) elt.missed = true;
        };
        elt.addEventListener("htmx:sseMessage", elt.hears);
        elt.missed = false;
    },
    settled({ target, detail: { requestConfig } }) {
        const old = requestConfig?.elt;
        if (!old?.missed || old.isConnected || !target.classList.contains("live")) return;
        old.missed = false;
        target.dispatchEvent(new CustomEvent("late", { bubbles: true }));
    },

    // EventSource reconnects by itself after a dropped connection. If it
    // still has none after a while, the token is no longer valid: a new page
    // brings a new one.
    reconnect() {
        clearTimeout(game.reload);
        game.reload = setTimeout(() => location.reload(), 8000);
    },
};

// The map of the galaxy page is a script of its own, loaded with PixiJS when
// it is needed first.
game.showMap ??= async () => {
    const place = document.querySelector("#map");
    if (!place) return;
    try {
        game.map = await import(place.dataset.script);
        await game.map.show();
    } catch (error) {
        console.error(error);
        const text = "The map cannot be drawn: it needs WebGL. The table shows the same planets.";
        place.querySelector(".loading")?.replaceChildren(text);
    }
};

document.addEventListener("DOMContentLoaded", () => {
    const { now } = document.querySelector("#app")?.dataset ?? {};
    if (now) game.skew = Number(now) - Date.now();
    game.tick();
    game.showMap();
    setInterval(game.tick, 500);
});
document.addEventListener("htmx:beforeRequest", game.asks);
document.addEventListener("htmx:afterSettle", game.settled);
document.addEventListener("htmx:sseOpen", () => clearTimeout(game.reload));
document.addEventListener("htmx:sseBeforeMessage", game.seen);
// The window over the page: open while there is something in it.
game.showModal ??= () => {
    const modal = document.querySelector("#modal");
    if (!modal) return;
    // Closed with Escape as well.
    modal.onclose ??= () => modal.replaceChildren();
    const full = modal.childElementCount > 0;
    if (full && !modal.open) modal.showModal();
    if (!full && modal.open) modal.close();
};

document.addEventListener("htmx:afterSwap", () => {
    game.showModal();
    game.showMap();
});
document.addEventListener("click", ({ target }) => {
    // A click beside the window hits the dialog itself.
    const what = target.id === "modal" ? "#modal" : target.closest?.("[data-close]")?.dataset.close;
    if (!what) return;
    document.querySelector(what).replaceChildren();
    game.showModal();
    game.showMap();
});
document.addEventListener("htmx:responseError", game.refused);
document.addEventListener("htmx:sendError", game.refused);
// The menu marks its page itself after a click on browser back or forward.
document.addEventListener("htmx:historyRestore", () => location.reload());
