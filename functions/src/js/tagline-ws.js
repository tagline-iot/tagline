// tagline-ws: lets htmx's ws extension swap events from a tagline stream
// (ADR-0009, ADR-0010). Use it with ws: hx-ext="ws, tagline-ws".
//
// The stream hub sends each WebSocket event as {"id", "type", "data"} JSON,
// while the ws extension swaps HTML. This hands the ws extension the event's
// data when it is text (an HTML fragment, swapped out of band by id), and
// nothing for other events. Hub events whose type starts with "_" (_gap,
// _error) are triggered on the socket element as "tagline:gap" and
// "tagline:error", with the event's data as detail.
(function () {
    htmx.defineExtension("tagline-ws", {
        transformResponse: function (text, xhr, elt) {
            // Only WebSocket and SSE messages arrive without a request.
            if (xhr) return text;
            var event;
            try {
                event = JSON.parse(text);
            } catch (e) {
                return text;
            }
            if (!event || typeof event !== "object" || typeof event.type !== "string" || !("data" in event)) return text;
            if (event.type.charAt(0) === "_") {
                htmx.trigger(elt, "tagline:" + event.type.slice(1), event.data);
                return "";
            }
            return typeof event.data === "string" ? event.data : "";
        },
    });
})();
