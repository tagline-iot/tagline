// HTTP adapter for platform tenant administration through the private
// reconciler OrchestratorService. Deploy only in the reserved _default tenant.
import { Router } from "tagline:http";
import { AdminClient } from "tagline:lns-admin";

const app = new Router();
const admin = new AdminClient();

app.get("/tenants", async () => admin.listTenants({ limit: 100 }));
app.get("/tenants/:tenant", async (req) => {
    const tenantId = req.params.tenant;
    const [status, endpoints] = await Promise.all([
        admin.getStatus(tenantId),
        admin.getEndpoints(tenantId),
    ]);
    return { status, endpoints };
});

export const handler = app.handler();
