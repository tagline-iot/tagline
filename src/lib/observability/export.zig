//! Bounded asynchronous telemetry export (ADR-0008). `ExportBuffer`,
//! `otlp_json` and `otlp_config` are pure; `Exporter` runs on the run queue
//! and `otlp_http` on libuv.
//!
//! Port of the `observability_export` library (lib/observability/export).

pub const ExportBuffer = @import("export/export_buffer.zig").ExportBuffer;
pub const Push = @import("export/export_buffer.zig").Push;
pub const otlp_json = @import("export/otlp_json.zig");
pub const otlp_config = @import("export/otlp_config.zig");
pub const otlp_http = @import("export/otlp_http.zig");
pub const exporter = @import("export/exporter.zig");
pub const Exporter = exporter.Exporter;

// PORT STATUS
// source: lib/observability/export/dune (library observability_export)
// status: complete
