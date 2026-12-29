// Document trigger on game_reports (creates only): tells the player's open
// pages about a new report. Whatever writes a report need not know how
// players hear of it.
import { transaction } from "tagline:data";
import { tell } from "../world/live.js";
import { ReportToast } from "../views/toasts.js";

export function handler({ data }) {
    transaction((tx) => {
        tell(tx, data.playerId, "toast", String(ReportToast(data)));
        tell(tx, data.playerId, "reports");
    });
}
