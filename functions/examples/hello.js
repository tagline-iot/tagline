import { kv } from "tagline:data";
import { log } from "tagline:log";

export async function handler(event, context) {
    const count = await kv.increment("hello-count", 1);
    log.info("greeting", event.name, "count", count);
    return {
        statusCode: 200,
        body: { message: `Hello ${event.name}`, count, invocationId: context.invocationId },
    };
}
