// Document trigger narrowed to one document: settings/global, updates only.
// Changes to other settings documents do not invoke it.
import { kv } from "tagline:data";
import { log } from "tagline:log";

export async function handler(event) {
    const changes = await kv.increment("settings-changes", 1);
    await kv.put("settings-latest", event.data);
    log.info(`settings/global is now version ${event.version} (change #${changes})`);
}
