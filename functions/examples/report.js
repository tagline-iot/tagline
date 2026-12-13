// Cron worker: event = {worker, messages: [{topic: "<cron expression>", scheduledAtMs, ...}]}
// Summarises the latest sensor readings into reports/latest.
import { db } from "tagline:data";
import { log } from "tagline:log";

export async function handler(event) {
    const page = await db.query("readings", { orderBy: "temp", limit: 100 });
    const temps = page.docs.map((d) => d.data.temp).filter((t) => typeof t === "number");
    const report = {
        sensors: temps.length,
        min: temps.length ? Math.min(...temps) : null,
        max: temps.length ? Math.max(...temps) : null,
        scheduledAtMs: event.messages[0]?.scheduledAtMs ?? null,
    };
    await db.set("reports", "latest", report);
    log.info(`report: ${report.sensors} sensors, min ${report.min}, max ${report.max}`);
    return report;
}
