const context_mod = @import("../../../lib/http/context.zig");
const api_metadata_mod = @import("../api_metadata.zig");
const handler_mod = @import("../handler.zig");

const swagger_html =
    \\<!doctype html><html><head><meta charset="utf-8"><title>Tenant Management API</title><link rel="stylesheet" href="https://unpkg.com/swagger-ui-dist@5/swagger-ui.css"></head><body><div id="swagger-ui"></div><script src="https://unpkg.com/swagger-ui-dist@5/swagger-ui-bundle.js"></script><script>SwaggerUIBundle({url:'/openapi.json',dom_id:'#swagger-ui'});</script></body></html>
;

const OpenApiHandler = handler_mod.requestInterface(struct {
    pub fn handle(ctx: *context_mod.Context) !void {
        const document = try api_metadata_mod.documentAlloc(ctx.allocator);
        ctx.res.setOwnedBody(.ok, "application/vnd.oai.openapi+json;version=3.0", document);
    }
});

const DocsHandler = handler_mod.requestInterface(struct {
    pub fn handle(ctx: *context_mod.Context) !void {
        ctx.res.setText(.ok, swagger_html);
        ctx.res.content_type = "text/html; charset=utf-8";
    }
});

pub const spec = OpenApiHandler.handle;
pub const docs = DocsHandler.handle;
