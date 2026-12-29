//! `tagline-fn deploy | list | invoke | worker | workflow | stream | secret | asset | debug`:
//! manage functions (ADR-0006), workers (ADR-0008), workflows (ADR-0016),
//! streams (ADR-0009) and tenant secrets on a running server through its HTTP API. The
//! server validates, versions and activates; this side builds the request,
//! checks the manifest or spec early for a readable error, and prints the
//! server's answer.

const std = @import("std");
const functions = @import("functions");
const invocation_format = @import("invocation_format.zig");
const local_run = @import("local.zig");

pub const usage =
    \\usage: tagline-fn deploy <tenant> <name> <handler.js> [manifest options] [server options]
    \\       tagline-fn list <tenant> [server options]
    \\       tagline-fn invoke <tenant> <name> [event-json] [--async] [server options]
    \\       tagline-fn worker deploy <tenant> <name> [handler.js] [worker options] [manifest options] [server options]
    \\       tagline-fn worker list <tenant> [server options]
    \\       tagline-fn worker status|pause|resume|delete <tenant> <name> [server options]
    \\       tagline-fn workflow deploy <tenant> <name> <definition.json> [server options]
    \\       tagline-fn workflow start <tenant> <name> [input-json] [--run-id <id>] [server options]
    \\       tagline-fn workflow runs <tenant> <name> [--status <status>] [--limit <n>] [--before <cursor>] [server options]
    \\       tagline-fn workflow run|cancel <tenant> <name> <run-id> [server options]
    \\       tagline-fn workflow list <tenant> [server options]
    \\       tagline-fn stream token <tenant> <channel>... [--ttl <seconds>] [--send] [server options]
    \\       tagline-fn stream list <tenant> [server options]
    \\       tagline-fn secret set <tenant> <name> [<value> | - | --from-file <path>] [server options]
    \\       tagline-fn secret list <tenant> [server options]
    \\       tagline-fn secret delete <tenant> <name> [server options]
    \\       tagline-fn asset put <tenant> <file-or-directory> [--prefix <path>] [server options]
    \\       tagline-fn asset list <tenant> [server options]
    \\       tagline-fn asset delete <tenant> <path> [server options]
    \\       tagline-fn logs <tenant> [function] [--failed | --status <status>] [--trigger <trigger>] [--trace <trace-id>] [--limit <n>] [--follow] [--json] [server options]
    \\       tagline-fn logs <tenant> --id <invocation-id> [--json] [server options]
    \\       tagline-fn replay <tenant> <invocation-id> [--data <path>] [--secret <name>=<value>]... [server options]
    \\       tagline-fn debug <tenant> [function] [event-json] [--invocation <id>] [--worker <name>] [--version <n>] [--source <file>] [--json] [server options]
    \\
    \\deploy registers <handler.js> as the next version of function <name> for
    \\<tenant> and makes it active; the first deploy creates the tenant. With no
    \\trigger options the function gets an HTTP trigger. The local files that
    \\<handler.js> imports (./x.js, ../shared/y.js) are deployed with it; packages
    \\cannot be imported.
    \\
    \\manifest options:
    \\  --manifest <path>        a complete manifest (JSON); excludes the options below
    \\  --handler <name>         exported handler name (default: handler)
    \\  --description <text>     what it is for, shown in platform admin; for worker deploy,
    \\                           the worker's description
    \\  --http                   HTTP trigger (POST /fn/<tenant>/<name>, JSON body as the event)
    \\  --request                HTTP trigger whose event is the whole request: any method and
    \\                           sub-path (/fn/<tenant>/<name>/...), query, headers, cookies, body
    \\  --public                 HTTP trigger anyone may call, without admin credentials
    \\  --no-trigger             no trigger at all: only workflows run the function
    \\  --every <seconds>        schedule trigger; repeatable
    \\  --on <collection>[/<id>|/<prefix>*][:ops]
    \\                           document trigger on a collection, one document, or
    \\                           ids with a prefix; ops = create,update,delete; repeatable
    \\  --on-stream <channel>[:events]
    \\                           stream trigger: WebSocket client messages on the channel
    \\                           (<prefix>* for several, * for all); events =
    \\                           message,connect,disconnect; repeatable
    \\  --kv <r|rw>              kv grant
    \\  --documents <coll>=<r|w|rw>  document grant (coll may be *); repeatable
    \\  --publish <dest>         publish grant (topic, function:<name>, stream:<channel>, or
    \\                           stream:<prefix>* for channels by prefix); repeatable
    \\  --secret <name>          grant reading tenant secret <name> (tagline:secrets); repeatable
    \\  --jwks <url>             grant fetching a JSON Web Key Set for jwt.verify (https, or
    \\                           http on localhost); repeatable
    \\  --workflow <name>        grant starting runs of workflow <name> (tagline:workflow); repeatable
    \\  --timeout-ms <n>  --cpu-ms <n>  --memory-mb <n>  --concurrency <n>
    \\  --log-level <level>      debug, info (default), warn or error: lower lines are dropped
    \\  --capture-events         keep a redacted copy of each event for 24 hours, for
    \\                           tagline-fn replay
    \\  --dry-run                print the request body instead of sending it
    \\
    \\worker deploy creates or replaces worker <name>, which feeds messages from
    \\a source to a function in batches, or runs it on a cron schedule. With
    \\<handler.js>, the function is deployed first (with no trigger unless
    \\trigger options are given).
    \\
    \\worker options:
    \\  --spec <path>            a complete worker spec (JSON); excludes the options below
    \\  --function <name>        the function to feed (default: the worker's name)
    \\  --cron <expression>      run on a schedule, in UTC: "*/15 * * * *", "0 3 * * mon-fri", @daily
    \\  --source <url>           mqtt://host[:port] (instead of --cron)
    \\  --topic <filter>         topic filter, + and # allowed; repeatable, at least one
    \\  --qos <0|1>              subscription QoS (default: 1)
    \\  --client-id <id>         MQTT client ID (default: tagline-<tenant>-<name>)
    \\  --keepalive <seconds>    MQTT keepalive (default: 30)
    \\  --clean-session          do not keep the broker session across reconnects
    \\  --batch <n>              messages per invocation (default: 100)
    \\  --max-wait-ms <n>        flush a partial batch after this long (default: 500)
    \\  --max-bytes <n>          bytes per batch, and largest message (default: 262144)
    \\  --max-pending <n>        stop reading at this many undelivered batches (default: 100)
    \\
    \\workflow deploy saves the definition in <definition.json> as the next
    \\version of workflow <name>; the server checks it, and that every function
    \\it names is deployed. workflow start starts a run with the input (default
    \\{}) and prints its runId; with --run-id, starting again starts nothing new.
    \\workflow runs lists runs newest first (--status running, succeeded, failed
    \\or cancelled; --before takes the "next" cursor of a page); workflow run
    \\shows one with its history and branch runs; workflow cancel stops it.
    \\
    \\stream token issues a token for subscribing to channels (* for all) at
    \\GET /stream/<tenant>/<channel>?token=...; --ttl defaults to 3600 (max 86400).
    \\With --send, WebSocket clients may also send messages, which invoke functions
    \\deployed with --on-stream. Functions publish with publish("stream:<channel>",
    \\type, data), or answer one client with "stream:<channel>@<connectionId>", given
    \\a --publish stream:<channel> grant. /streams/dashboard charts a channel.
    \\
    \\secret set stores a tenant secret that functions granted --secret <name>
    \\read with tagline:secrets. The value is the argument, the file of
    \\--from-file, or standard input with - (one trailing newline is dropped);
    \\prefer the last two, which keep it out of shell history. secret list
    \\shows names and update times, never values.
    \\
    \\asset put uploads a file, or every file under a directory, as tenant
    \\static assets served at /static/<tenant>/<path> (ADR-0011). Paths are
    \\relative to the directory (a file's own name), under --prefix if given.
    \\Unchanged files are skipped; hidden files and files of types the server
    \\does not serve (such as .html) are reported and skipped.
    \\
    \\debug creates a debug session on the server (ADR-0013) and prints a DevTools
    \\URL and a VS Code attach entry. The run uses the function's active version
    \\(or --version) with the event given, the captured event of --invocation, or
    \\for a cron --worker its next firing. Its writes go to a copy of the tenant
    \\data and are discarded. The URL admits one connection; the session ends
    \\with the run, after 10 minutes without a debugger message, or after 30.
    \\--source names your copy of the function's file: the debugger shows it,
    \\so breakpoints set there in VS Code or DevTools apply. --json prints the
    \\server's answer instead.
    \\
    \\server options:
    \\  --url <url>              server base URL (default: $TAGLINE_URL or http://127.0.0.1:8080)
    \\  --user <name>            admin user (default: $TAGLINE_ADMIN_USER)
    \\  --password <secret>      admin password (default: $TAGLINE_ADMIN_PASS; prefer the variable)
    \\
;

pub const max_source_bytes = 1024 * 1024;

pub const Command = enum { deploy, list, invoke, worker, workflow, stream, secret, asset, logs, replay, debug };

pub const WorkflowAction = enum { deploy, start, runs, run, cancel, list };

pub const WorkerAction = enum { deploy, list, status, pause, @"resume", delete };

pub const StreamAction = enum { token, list };

pub const SecretAction = enum { set, list, delete };

pub const AssetAction = enum { put, list, delete };

/// Worker spec options; `null` and empty mean "not given".
pub const WorkerFlags = struct {
    function: ?[]const u8 = null,
    source: ?[]const u8 = null,
    cron: ?[]const u8 = null,
    topics: std.ArrayList([]const u8) = .empty,
    qos: ?u32 = null,
    client_id: ?[]const u8 = null,
    keepalive_s: ?u32 = null,
    clean_session: bool = false,
    max_messages: ?u32 = null,
    max_wait_ms: ?u32 = null,
    max_bytes: ?u32 = null,
    max_pending_batches: ?u32 = null,
    description: ?[]const u8 = null,

    fn deinit(self: *WorkerFlags, allocator: std.mem.Allocator) void {
        self.topics.deinit(allocator);
    }

    fn anySource(self: WorkerFlags) bool {
        return self.source != null or self.cron != null or self.topics.items.len != 0 or self.qos != null or self.client_id != null or
            self.keepalive_s != null or self.clean_session or self.max_messages != null or self.max_wait_ms != null or
            self.max_bytes != null or self.max_pending_batches != null or self.description != null;
    }
};

const Server = struct {
    url: []const u8 = "http://127.0.0.1:8080",
    user: ?[]const u8 = null,
    password: ?[]const u8 = null,
};

/// Manifest options; `null` and empty mean "not given".
pub const ManifestFlags = struct {
    handler: ?[]const u8 = null,
    description: ?[]const u8 = null,
    http: bool = false,
    /// HTTP trigger with `"event": "request"`; implies `http`.
    http_request: bool = false,
    /// HTTP trigger with `"auth": "none"`; implies `http`.
    public: bool = false,
    every: std.ArrayList(u32) = .empty,
    on: std.ArrayList([]const u8) = .empty,
    on_stream: std.ArrayList([]const u8) = .empty,
    kv: ?[]const u8 = null,
    documents: std.ArrayList([]const u8) = .empty,
    publish: std.ArrayList([]const u8) = .empty,
    secrets: std.ArrayList([]const u8) = .empty,
    jwks: std.ArrayList([]const u8) = .empty,
    workflows: std.ArrayList([]const u8) = .empty,
    timeout_ms: ?u32 = null,
    cpu_ms: ?u32 = null,
    memory_mb: ?u32 = null,
    concurrency: ?u32 = null,
    log_level: ?functions.runtime.LogLevel = null,
    capture_events: bool = false,
    /// Without trigger flags, write `"triggers": []` instead of leaving the
    /// server's default HTTP trigger.
    no_default_trigger: bool = false,
    /// `--no-trigger`: only a workflow runs the function. Not with a trigger.
    no_trigger: bool = false,

    fn deinit(self: *ManifestFlags, allocator: std.mem.Allocator) void {
        self.every.deinit(allocator);
        self.on.deinit(allocator);
        self.on_stream.deinit(allocator);
        self.documents.deinit(allocator);
        self.publish.deinit(allocator);
        self.secrets.deinit(allocator);
        self.jwks.deinit(allocator);
        self.workflows.deinit(allocator);
    }

    fn any(self: ManifestFlags) bool {
        return self.no_trigger or self.handler != null or self.description != null or self.http or self.http_request or self.public or self.every.items.len != 0 or self.on.items.len != 0 or self.on_stream.items.len != 0 or
            self.kv != null or self.documents.items.len != 0 or self.publish.items.len != 0 or
            self.secrets.items.len != 0 or self.jwks.items.len != 0 or self.workflows.items.len != 0 or
            self.timeout_ms != null or self.cpu_ms != null or self.memory_mb != null or self.concurrency != null or
            self.log_level != null or self.capture_events;
    }
};

/// `tagline-fn logs` options.
const LogsFlags = struct {
    failed: bool = false,
    status: ?[]const u8 = null,
    trigger: ?[]const u8 = null,
    trace: ?[]const u8 = null,
    limit: ?u32 = null,
    follow: bool = false,
    json: bool = false,
    id: ?[]const u8 = null,
};

/// `tagline-fn debug` options.
pub const DebugFlags = struct {
    invocation: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    version: ?u32 = null,
    /// The local copy of the function's file, as a `file://` URL.
    source_url: ?[]const u8 = null,
    json: bool = false,
};

const Options = struct {
    positional: std.ArrayList([]const u8) = .empty,
    server: Server = .{},
    manifest_path: ?[]const u8 = null,
    flags: ManifestFlags = .{},
    async_invoke: bool = false,
    dry_run: bool = false,
    worker_action: ?WorkerAction = null,
    stream_action: ?StreamAction = null,
    ttl_seconds: ?u32 = null,
    stream_send: bool = false,
    secret_action: ?SecretAction = null,
    workflow_action: ?WorkflowAction = null,
    /// `tagline-fn workflow start --run-id`, and `runs` filters.
    run_id: ?[]const u8 = null,
    run_status: ?[]const u8 = null,
    run_limit: ?u32 = null,
    run_before: ?[]const u8 = null,
    asset_action: ?AssetAction = null,
    prefix: ?[]const u8 = null,
    from_file: ?[]const u8 = null,
    spec_path: ?[]const u8 = null,
    worker: WorkerFlags = .{},
    logs: LogsFlags = .{},
    /// `tagline-fn replay`: the local data file and secrets.
    replay_data: ?[]const u8 = null,
    replay_secrets: std.ArrayList([]const u8) = .empty,
    debug: DebugFlags = .{},
    /// `tagline-fn debug --source`: a path, made a URL before the request.
    debug_source: ?[]const u8 = null,

    fn deinit(self: *Options, allocator: std.mem.Allocator) void {
        self.positional.deinit(allocator);
        self.replay_secrets.deinit(allocator);
        self.flags.deinit(allocator);
        self.worker.deinit(allocator);
    }

    /// Deploys something: manifest options apply.
    fn deploys(self: *const Options, command: Command) bool {
        return command == .deploy or (command == .worker and self.worker_action == .deploy);
    }
};

pub fn main(init: std.process.Init, command: Command, arguments: *std.process.Args.Iterator) u8 {
    const allocator = init.gpa;
    var options = Options{};
    defer options.deinit(allocator);
    if (init.environ_map.get("TAGLINE_URL")) |url| options.server.url = url;
    options.server.user = init.environ_map.get("TAGLINE_ADMIN_USER");
    options.server.password = init.environ_map.get("TAGLINE_ADMIN_PASS");
    if (command == .worker) {
        const action = arguments.next() orelse "";
        if (std.mem.eql(u8, action, "--help") or std.mem.eql(u8, action, "-h")) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        options.worker_action = std.meta.stringToEnum(WorkerAction, action) orelse {
            std.debug.print("error: worker takes deploy, list, status, pause, resume or delete\n\n{s}", .{usage});
            return 2;
        };
    }
    if (command == .stream) {
        const action = arguments.next() orelse "";
        if (std.mem.eql(u8, action, "--help") or std.mem.eql(u8, action, "-h")) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        options.stream_action = std.meta.stringToEnum(StreamAction, action) orelse {
            std.debug.print("error: stream takes token or list\n\n{s}", .{usage});
            return 2;
        };
    }
    if (command == .secret) {
        const action = arguments.next() orelse "";
        if (std.mem.eql(u8, action, "--help") or std.mem.eql(u8, action, "-h")) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        options.secret_action = std.meta.stringToEnum(SecretAction, action) orelse {
            std.debug.print("error: secret takes set, list or delete\n\n{s}", .{usage});
            return 2;
        };
    }
    if (command == .workflow) {
        const action = arguments.next() orelse "";
        if (std.mem.eql(u8, action, "--help") or std.mem.eql(u8, action, "-h")) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        options.workflow_action = std.meta.stringToEnum(WorkflowAction, action) orelse {
            std.debug.print("error: workflow takes deploy, start, runs, run, cancel or list\n\n{s}", .{usage});
            return 2;
        };
    }
    if (command == .asset) {
        const action = arguments.next() orelse "";
        if (std.mem.eql(u8, action, "--help") or std.mem.eql(u8, action, "-h")) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        options.asset_action = std.meta.stringToEnum(AssetAction, action) orelse {
            std.debug.print("error: asset takes put, list or delete\n\n{s}", .{usage});
            return 2;
        };
    }
    parseArgs(allocator, command, arguments, &options) catch |err| {
        if (err == error.Help) {
            std.debug.print("{s}", .{usage});
            return 0;
        }
        std.debug.print("error: {s}\n\n{s}", .{ argumentMessage(err), usage });
        return 2;
    };
    return switch (command) {
        .deploy => deploy(init, &options),
        .list => list(init, &options),
        .invoke => invoke(init, &options),
        .worker => worker(init, &options),
        .workflow => workflow(init, &options),
        .stream => stream(init, &options),
        .secret => secret(init, &options),
        .asset => asset(init, &options),
        .logs => logs(init, &options),
        .replay => replay(init, &options),
        .debug => debug(init, &options),
    } catch |err| fail("{s}", .{@errorName(err)});
}

fn argumentMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.MissingOptionValue => "an option is missing its value",
        error.UnknownOption => "unknown option",
        error.WrongArgumentCount => "wrong number of arguments",
        error.ManifestAndFlags => "--manifest cannot be combined with other manifest options",
        error.SpecAndFlags => "--spec cannot be combined with other worker options",
        error.ManifestWithoutSource => "manifest options need <handler.js>",
        error.InvalidQos => "--qos takes 0 or 1",
        error.InvalidNumber => "expected a positive number",
        error.InvalidKvGrant => "--kv takes r or rw",
        error.NotForThisCommand => "that option does not apply to this command",
        error.InvalidLogLevel => "--log-level takes debug, info, warn or error",
        error.InvalidLimit => "--limit takes a number from 1 to 200",
        error.InvalidTraceId => "--trace takes a trace ID: 32 lowercase hex digits",
        error.InvalidQueryWord => "--status and --trigger take a word of a-z, 0-9 and _",
        error.IdAndFilters => "--id shows one invocation; it cannot be combined with filters or --follow",
        error.FailedAndStatus => "pass --failed or --status, not both",
        error.InvalidName => "names use lowercase letters, digits, '-' and '_' (at most 64)",
        error.NoDebugTarget => "name a function, a --worker or an --invocation",
        error.FunctionAndWorker => "name a function or a --worker, not both",
        error.EventAndInvocation => "give an event or an --invocation, not both",
        error.InvalidEvent => "the event must be JSON",
        error.InvalidRunId => "a run ID is 1-64 letters, digits, '-', '_' or '.'",
        error.InvalidRunLimit => "--limit takes a number from 1 to 100",
        else => @errorName(err),
    };
}

fn parseArgs(allocator: std.mem.Allocator, command: Command, arguments: *std.process.Args.Iterator, options: *Options) !void {
    const flags = &options.flags;
    while (arguments.next()) |argument| {
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return error.Help;
        if (!std.mem.startsWith(u8, argument, "--") or std.mem.eql(u8, argument, "-")) {
            try options.positional.append(allocator, argument);
            continue;
        }
        // Options without a value.
        if (std.mem.eql(u8, argument, "--http")) {
            if (!options.deploys(command)) return error.NotForThisCommand;
            flags.http = true;
            continue;
        } else if (std.mem.eql(u8, argument, "--request") or std.mem.eql(u8, argument, "--public")) {
            if (!options.deploys(command)) return error.NotForThisCommand;
            if (argument[2] == 'r') flags.http_request = true else flags.public = true;
            continue;
        } else if (std.mem.eql(u8, argument, "--no-trigger")) {
            if (!options.deploys(command)) return error.NotForThisCommand;
            flags.no_trigger = true;
            continue;
        } else if (std.mem.eql(u8, argument, "--dry-run")) {
            if (!options.deploys(command)) return error.NotForThisCommand;
            options.dry_run = true;
            continue;
        } else if (std.mem.eql(u8, argument, "--capture-events")) {
            if (!options.deploys(command)) return error.NotForThisCommand;
            flags.capture_events = true;
            continue;
        } else if (std.mem.eql(u8, argument, "--clean-session")) {
            if (command != .worker or !options.deploys(command)) return error.NotForThisCommand;
            options.worker.clean_session = true;
            continue;
        } else if (std.mem.eql(u8, argument, "--send")) {
            if (options.stream_action != .token) return error.NotForThisCommand;
            options.stream_send = true;
            continue;
        } else if (std.mem.eql(u8, argument, "--async")) {
            if (command != .invoke) return error.NotForThisCommand;
            options.async_invoke = true;
            continue;
        } else if (command == .debug and std.mem.eql(u8, argument, "--json")) {
            options.debug.json = true;
            continue;
        } else if (std.mem.eql(u8, argument, "--failed") or std.mem.eql(u8, argument, "--follow") or std.mem.eql(u8, argument, "--json")) {
            if (command != .logs) return error.NotForThisCommand;
            if (std.mem.eql(u8, argument, "--failed")) {
                options.logs.failed = true;
            } else if (std.mem.eql(u8, argument, "--follow")) {
                options.logs.follow = true;
            } else options.logs.json = true;
            continue;
        }
        const value = arguments.next() orelse return error.MissingOptionValue;
        if (std.mem.eql(u8, argument, "--url")) {
            options.server.url = value;
        } else if (std.mem.eql(u8, argument, "--user")) {
            options.server.user = value;
        } else if (std.mem.eql(u8, argument, "--password")) {
            options.server.password = value;
        } else if (std.mem.eql(u8, argument, "--ttl")) {
            if (options.stream_action != .token) return error.NotForThisCommand;
            options.ttl_seconds = try positive(value);
        } else if (std.mem.eql(u8, argument, "--prefix")) {
            if (options.asset_action != .put) return error.NotForThisCommand;
            options.prefix = std.mem.trim(u8, value, "/");
        } else if (std.mem.eql(u8, argument, "--from-file")) {
            if (options.secret_action != .set) return error.NotForThisCommand;
            options.from_file = value;
        } else if (command == .workflow) {
            const action = options.workflow_action.?;
            if (std.mem.eql(u8, argument, "--run-id") and action == .start) {
                if (!functions.host.validRunId(value)) return error.InvalidRunId;
                options.run_id = value;
            } else if (std.mem.eql(u8, argument, "--status") and action == .runs) {
                options.run_status = try queryWord(value);
            } else if (std.mem.eql(u8, argument, "--limit") and action == .runs) {
                const limit = try positive(value);
                if (limit > 100) return error.InvalidRunLimit;
                options.run_limit = limit;
            } else if (std.mem.eql(u8, argument, "--before") and action == .runs) {
                _ = std.fmt.parseInt(i64, value, 10) catch return error.InvalidNumber;
                options.run_before = value;
            } else return error.UnknownOption;
        } else if (command == .replay) {
            if (std.mem.eql(u8, argument, "--data")) {
                options.replay_data = value;
            } else if (std.mem.eql(u8, argument, "--secret")) {
                try options.replay_secrets.append(allocator, value);
            } else return error.UnknownOption;
        } else if (command == .debug) {
            if (std.mem.eql(u8, argument, "--invocation")) {
                options.debug.invocation = value;
            } else if (std.mem.eql(u8, argument, "--worker")) {
                if (!functions.manifest.validName(value)) return error.InvalidName;
                options.debug.worker = value;
            } else if (std.mem.eql(u8, argument, "--version")) {
                options.debug.version = try positive(value);
            } else if (std.mem.eql(u8, argument, "--source")) {
                options.debug_source = value;
            } else return error.UnknownOption;
        } else if (command == .logs) {
            if (std.mem.eql(u8, argument, "--status")) {
                options.logs.status = try queryWord(value);
            } else if (std.mem.eql(u8, argument, "--trigger")) {
                options.logs.trigger = try queryWord(value);
            } else if (std.mem.eql(u8, argument, "--trace")) {
                if (!functions.trace.validTraceId(value)) return error.InvalidTraceId;
                options.logs.trace = value;
            } else if (std.mem.eql(u8, argument, "--limit")) {
                const limit = try positive(value);
                if (limit > 200) return error.InvalidLimit;
                options.logs.limit = limit;
            } else if (std.mem.eql(u8, argument, "--id")) {
                options.logs.id = value;
            } else return error.UnknownOption;
        } else if (!options.deploys(command)) {
            return error.UnknownOption;
        } else if (command == .worker and try parseWorkerOption(allocator, argument, value, options)) {
            continue;
        } else if (std.mem.eql(u8, argument, "--manifest")) {
            options.manifest_path = value;
        } else if (std.mem.eql(u8, argument, "--handler")) {
            flags.handler = value;
        } else if (std.mem.eql(u8, argument, "--description")) {
            flags.description = value;
        } else if (std.mem.eql(u8, argument, "--every")) {
            try flags.every.append(allocator, try positive(value));
        } else if (std.mem.eql(u8, argument, "--on")) {
            try flags.on.append(allocator, value);
        } else if (std.mem.eql(u8, argument, "--on-stream")) {
            try flags.on_stream.append(allocator, value);
        } else if (std.mem.eql(u8, argument, "--kv")) {
            if (!std.mem.eql(u8, value, "r") and !std.mem.eql(u8, value, "rw")) return error.InvalidKvGrant;
            flags.kv = value;
        } else if (std.mem.eql(u8, argument, "--documents")) {
            try flags.documents.append(allocator, value);
        } else if (std.mem.eql(u8, argument, "--publish")) {
            try flags.publish.append(allocator, value);
        } else if (std.mem.eql(u8, argument, "--secret")) {
            try flags.secrets.append(allocator, value);
        } else if (std.mem.eql(u8, argument, "--jwks")) {
            try flags.jwks.append(allocator, value);
        } else if (std.mem.eql(u8, argument, "--workflow")) {
            if (!functions.manifest.validName(value)) return error.InvalidName;
            try flags.workflows.append(allocator, value);
        } else if (std.mem.eql(u8, argument, "--timeout-ms")) {
            flags.timeout_ms = try positive(value);
        } else if (std.mem.eql(u8, argument, "--cpu-ms")) {
            flags.cpu_ms = try positive(value);
        } else if (std.mem.eql(u8, argument, "--memory-mb")) {
            flags.memory_mb = try positive(value);
        } else if (std.mem.eql(u8, argument, "--concurrency")) {
            flags.concurrency = try positive(value);
        } else if (std.mem.eql(u8, argument, "--log-level")) {
            flags.log_level = std.meta.stringToEnum(functions.runtime.LogLevel, value) orelse return error.InvalidLogLevel;
        } else return error.UnknownOption;
    }
    const count = options.positional.items.len;
    const valid_count = switch (command) {
        .deploy => count == 3,
        .list => count == 1,
        .invoke => count == 2 or count == 3,
        .worker => switch (options.worker_action.?) {
            .deploy => count == 2 or count == 3,
            .list => count == 1,
            else => count == 2,
        },
        .workflow => switch (options.workflow_action.?) {
            .deploy => count == 3,
            .start => count == 2 or count == 3,
            .runs => count == 2,
            .run, .cancel => count == 3,
            .list => count == 1,
        },
        .stream => switch (options.stream_action.?) {
            .token => count >= 2 and count <= 17,
            .list => count == 1,
        },
        .secret => switch (options.secret_action.?) {
            .set => if (options.from_file != null) count == 2 else count == 3,
            .list => count == 1,
            .delete => count == 2,
        },
        .asset => switch (options.asset_action.?) {
            .put, .delete => count == 2,
            .list => count == 1,
        },
        .logs => if (options.logs.id != null) count == 1 else count == 1 or count == 2,
        .replay => count == 2,
        .debug => count >= 1 and count <= 3,
    };
    if (!valid_count) return error.WrongArgumentCount;
    if (command == .logs) {
        const by_id = options.logs.id != null;
        const list_flags = options.logs.failed or options.logs.status != null or options.logs.trigger != null or options.logs.trace != null or options.logs.limit != null or options.logs.follow;
        if (by_id and list_flags) return error.IdAndFilters;
        if (options.logs.failed and options.logs.status != null) return error.FailedAndStatus;
    }
    if (command == .debug) try checkDebugArgs(options);
    if (options.manifest_path != null and flags.any()) return error.ManifestAndFlags;
    if (command == .worker) {
        if (options.spec_path != null and (options.worker.anySource() or options.worker.function != null)) return error.SpecAndFlags;
        if (count == 2 and (flags.any() or options.manifest_path != null)) return error.ManifestWithoutSource;
    }
}

/// Worker spec options; false when `argument` is not one.
fn parseWorkerOption(allocator: std.mem.Allocator, argument: []const u8, value: []const u8, options: *Options) !bool {
    const worker_flags = &options.worker;
    if (std.mem.eql(u8, argument, "--spec")) {
        options.spec_path = value;
    } else if (std.mem.eql(u8, argument, "--function")) {
        worker_flags.function = value;
    } else if (std.mem.eql(u8, argument, "--description")) {
        worker_flags.description = value;
    } else if (std.mem.eql(u8, argument, "--source")) {
        worker_flags.source = value;
    } else if (std.mem.eql(u8, argument, "--cron")) {
        worker_flags.cron = value;
    } else if (std.mem.eql(u8, argument, "--topic")) {
        try worker_flags.topics.append(allocator, value);
    } else if (std.mem.eql(u8, argument, "--qos")) {
        const qos = std.fmt.parseInt(u32, value, 10) catch return error.InvalidQos;
        if (qos > 1) return error.InvalidQos;
        worker_flags.qos = qos;
    } else if (std.mem.eql(u8, argument, "--client-id")) {
        worker_flags.client_id = value;
    } else if (std.mem.eql(u8, argument, "--keepalive")) {
        worker_flags.keepalive_s = try positive(value);
    } else if (std.mem.eql(u8, argument, "--batch")) {
        worker_flags.max_messages = try positive(value);
    } else if (std.mem.eql(u8, argument, "--max-wait-ms")) {
        worker_flags.max_wait_ms = std.fmt.parseInt(u32, value, 10) catch return error.InvalidNumber;
    } else if (std.mem.eql(u8, argument, "--max-bytes")) {
        worker_flags.max_bytes = try positive(value);
    } else if (std.mem.eql(u8, argument, "--max-pending")) {
        worker_flags.max_pending_batches = try positive(value);
    } else return false;
    return true;
}

fn positive(text: []const u8) !u32 {
    const value = std.fmt.parseInt(u32, text, 10) catch return error.InvalidNumber;
    if (value == 0) return error.InvalidNumber;
    return value;
}

// --- manifest ------------------------------------------------------------------------

pub const ManifestError = error{ InvalidDocumentGrant, InvalidDocumentTrigger, InvalidStreamTrigger, TriggerAndNoTrigger, OutOfMemory };

const On = struct {
    collection: []const u8,
    target: union(enum) { all, id: []const u8, prefix: []const u8 } = .all,
    ops: ?[]const u8 = null,
};

/// `<collection>[/<id>|/<prefix>*][:ops]`. Collections hold no `/` or `:`,
/// but ids may hold `:`, so after an id only a trailing `:` followed by
/// operation names is read as ops: `settings/a:b` names the id `a:b`.
fn parseOn(spec: []const u8) ManifestError!On {
    const end = std.mem.findAny(u8, spec, "/:") orelse spec.len;
    var on = On{ .collection = spec[0..end] };
    if (on.collection.len == 0) return error.InvalidDocumentTrigger;
    var rest = spec[end..];
    if (rest.len != 0 and rest[0] == '/') {
        rest = rest[1..];
        if (std.mem.findScalarLast(u8, rest, ':')) |colon| {
            if (validOps(rest[colon + 1 ..])) {
                on.ops = rest[colon + 1 ..];
                rest = rest[0..colon];
            }
        }
        if (rest.len == 0) return error.InvalidDocumentTrigger;
        if (rest[rest.len - 1] == '*') {
            if (rest.len == 1) return error.InvalidDocumentTrigger;
            on.target = .{ .prefix = rest[0 .. rest.len - 1] };
        } else on.target = .{ .id = rest };
    } else if (rest.len != 0) {
        // rest[0] == ':'
        on.ops = rest[1..];
    }
    if (on.ops) |ops| if (!validOps(ops)) return error.InvalidDocumentTrigger;
    return on;
}

fn validOps(names: []const u8) bool {
    var ops = std.mem.splitScalar(u8, names, ',');
    while (ops.next()) |op| {
        if (!std.mem.eql(u8, op, "create") and !std.mem.eql(u8, op, "update") and !std.mem.eql(u8, op, "delete")) return false;
    }
    return true;
}

/// The manifest the flags describe, as JSON. With no trigger flags the
/// `triggers` field is omitted, which means an HTTP trigger.
pub fn buildManifest(allocator: std.mem.Allocator, flags: ManifestFlags) ManifestError![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeManifest(&json, flags) catch |err| return switch (err) {
        error.WriteFailed => error.OutOfMemory,
        else => |other| other,
    };
    return out.toOwnedSlice();
}

fn writeManifest(json: *std.json.Stringify, flags: ManifestFlags) (ManifestError || std.Io.Writer.Error)!void {
    try json.beginObject();
    if (flags.handler) |handler| {
        try json.objectField("handler");
        try json.write(handler);
    }
    if (flags.description) |description| {
        try json.objectField("description");
        try json.write(description);
    }
    if (flags.timeout_ms != null or flags.cpu_ms != null or flags.memory_mb != null or flags.concurrency != null) {
        try json.objectField("limits");
        try json.beginObject();
        inline for (.{ "timeout_ms", "cpu_ms", "memory_mb", "concurrency" }) |name| {
            if (@field(flags, name)) |value| {
                try json.objectField(name);
                try json.write(value);
            }
        }
        try json.endObject();
    }
    if (flags.log_level) |level| {
        try json.objectField("log_level");
        try json.write(@tagName(level));
    }
    if (flags.capture_events) {
        try json.objectField("debug");
        try json.beginObject();
        try json.objectField("capture_events");
        try json.write(true);
        try json.endObject();
    }
    const http = flags.http or flags.http_request or flags.public;
    const any_trigger = http or flags.every.items.len != 0 or flags.on.items.len != 0 or flags.on_stream.items.len != 0;
    if (flags.no_trigger and any_trigger) return error.TriggerAndNoTrigger;
    if (any_trigger or flags.no_trigger or flags.no_default_trigger) {
        try json.objectField("triggers");
        try json.beginArray();
        if (http) {
            try json.beginObject();
            try json.objectField("type");
            try json.write("http");
            if (flags.http_request) {
                try json.objectField("event");
                try json.write("request");
            }
            if (flags.public) {
                try json.objectField("auth");
                try json.write("none");
            }
            try json.endObject();
        }
        for (flags.every.items) |seconds| try json.write(.{ .type = "schedule", .every_seconds = seconds });
        for (flags.on.items) |spec| {
            const on = try parseOn(spec);
            try json.beginObject();
            try json.objectField("type");
            try json.write("document");
            try json.objectField("collection");
            try json.write(on.collection);
            switch (on.target) {
                .all => {},
                .id => |id| {
                    try json.objectField("id");
                    try json.write(id);
                },
                .prefix => |prefix| {
                    try json.objectField("id_prefix");
                    try json.write(prefix);
                },
            }
            if (on.ops) |names| {
                try json.objectField("ops");
                try json.beginArray();
                var ops = std.mem.splitScalar(u8, names, ',');
                while (ops.next()) |op| try json.write(op);
                try json.endArray();
            }
            try json.endObject();
        }
        for (flags.on_stream.items) |spec| {
            const colon = std.mem.findScalar(u8, spec, ':');
            const channel = spec[0 .. colon orelse spec.len];
            if (channel.len == 0) return error.InvalidStreamTrigger;
            try json.beginObject();
            try json.objectField("type");
            try json.write("stream");
            try json.objectField("channel");
            try json.write(channel);
            if (colon) |index| {
                try json.objectField("events");
                try json.beginArray();
                var events = std.mem.splitScalar(u8, spec[index + 1 ..], ',');
                while (events.next()) |event| {
                    if (std.meta.stringToEnum(functions.manifest.StreamEventKind, event) == null) return error.InvalidStreamTrigger;
                    try json.write(event);
                }
                try json.endArray();
            }
            try json.endObject();
        }
        try json.endArray();
    }
    try json.objectField("grants");
    try json.beginObject();
    if (flags.kv) |kv| {
        try json.objectField("kv");
        try json.write(.{ .read = true, .write = std.mem.eql(u8, kv, "rw") });
    }
    if (flags.documents.items.len != 0) {
        try json.objectField("documents");
        try json.beginObject();
        for (flags.documents.items) |spec| {
            const equals = std.mem.findScalar(u8, spec, '=') orelse return error.InvalidDocumentGrant;
            const access = spec[equals + 1 ..];
            if (equals == 0) return error.InvalidDocumentGrant;
            try json.objectField(spec[0..equals]);
            if (std.mem.eql(u8, access, "r")) {
                try json.write(.{"read"});
            } else if (std.mem.eql(u8, access, "w")) {
                try json.write(.{"write"});
            } else if (std.mem.eql(u8, access, "rw")) {
                try json.write(.{ "read", "write" });
            } else return error.InvalidDocumentGrant;
        }
        try json.endObject();
    }
    if (flags.publish.items.len != 0) {
        try json.objectField("publish");
        try json.write(flags.publish.items);
    }
    if (flags.secrets.items.len != 0) {
        try json.objectField("secrets");
        try json.write(flags.secrets.items);
    }
    if (flags.jwks.items.len != 0) {
        try json.objectField("jwks");
        try json.write(flags.jwks.items);
    }
    if (flags.workflows.items.len != 0) {
        try json.objectField("workflows");
        try json.write(flags.workflows.items);
    }
    try json.endObject();
    try json.endObject();
}

// --- commands ------------------------------------------------------------------------

fn deploy(init: std.process.Init, options: *Options) !u8 {
    const tenant = options.positional.items[0];
    const name = options.positional.items[1];
    if (!functions.manifest.validTenantName(tenant) or !functions.manifest.validName(name))
        return fail("tenant and function names use lowercase letters, digits, '-' and '_' (at most 64)", .{});
    return deployFunction(init, options, tenant, name, options.positional.items[2]);
}

fn deployFunction(init: std.process.Init, options: *Options, tenant: []const u8, name: []const u8, path: []const u8) !u8 {
    const allocator = init.gpa;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    // The file and the local files it imports (ADR-0006 Bundles).
    var report: functions.bundle.Report = .{};
    defer report.deinit(allocator);
    var collected = functions.bundle.collect(allocator, io, path, max_source_bytes, &report) catch |err| return switch (err) {
        error.CannotRead, error.InvalidBundle => printReport(&report),
        error.TooManyFiles => fail("{s} imports more than {d} files", .{ path, functions.bundle.max_files }),
        error.InvalidPath => fail("{s}: the file name cannot be used in a function", .{path}),
        else => |other| other,
    };
    defer collected.deinit();
    var total: usize = 0;
    for (collected.files) |file| {
        if (file.source.len > max_source_bytes) return fail("{s} is larger than 1 MiB", .{file.path});
        if (!std.unicode.utf8ValidateSlice(file.source)) return fail("{s} is not UTF-8", .{file.path});
        total += file.source.len;
    }
    if (total > max_source_bytes) return fail("{s} and the files it imports are larger than 1 MiB together", .{path});
    if (collected.files.len > 1 and !options.dry_run) {
        std.debug.print("with {d} imported files:", .{collected.files.len - 1});
        for (collected.files[1..]) |file| std.debug.print(" {s}", .{file.path});
        std.debug.print("\n", .{});
    }

    const manifest_json = if (options.manifest_path) |manifest_path|
        cwd.readFileAlloc(io, manifest_path, allocator, .limited(64 * 1024)) catch |err| return fail("cannot read {s}: {s}", .{ manifest_path, @errorName(err) })
    else
        buildManifest(allocator, options.flags) catch |err| return switch (err) {
            error.TriggerAndNoTrigger => fail("--no-trigger excludes the trigger options", .{}),
            error.InvalidDocumentGrant => fail("--documents takes <collection>=<r|w|rw>", .{}),
            error.InvalidStreamTrigger => fail("--on-stream takes <channel>[:<event>[,<event>...]], events message, connect, disconnect", .{}),
            error.InvalidDocumentTrigger => fail("--on takes <collection>[/<id>|/<prefix>*][:<op>[,<op>...]], ops create, update, delete", .{}),
            error.OutOfMemory => err,
        };
    defer allocator.free(manifest_json);

    // The server validates again; checking here names the problem offline.
    var manifest = functions.manifest.parse(allocator, manifest_json) catch |err| return fail("invalid manifest: {s}", .{manifestMessage(err)});
    manifest.deinit();

    var body: std.Io.Writer.Allocating = .init(allocator);
    defer body.deinit();
    try body.writer.writeAll("{\"manifest\":");
    try body.writer.writeAll(manifest_json);
    try body.writer.writeAll(",\"source\":");
    try std.json.Stringify.value(collected.files[0].source, .{}, &body.writer);
    if (collected.files.len > 1) {
        try body.writer.writeAll(",\"entry\":");
        try std.json.Stringify.value(collected.entry, .{}, &body.writer);
        try body.writer.writeAll(",\"modules\":{");
        for (collected.files[1..], 0..) |file, index| {
            if (index > 0) try body.writer.writeAll(",");
            try std.json.Stringify.value(file.path, .{}, &body.writer);
            try body.writer.writeAll(":");
            try std.json.Stringify.value(file.source, .{}, &body.writer);
        }
        try body.writer.writeAll("}");
    }
    try body.writer.writeAll("}");

    if (options.dry_run) {
        try printStdout(io, body.written());
        return 0;
    }
    const target = try std.fmt.allocPrint(allocator, "/api/functions/{s}/{s}", .{ tenant, name });
    defer allocator.free(target);
    return send(init, options.server, .PUT, target, body.written());
}

/// A failed collection, as `file:line:column: error: message`; exits 1.
pub fn printReport(report: *const functions.bundle.Report) u8 {
    const message = report.message orelse "the function could not be compiled";
    if (report.file) |file| {
        std.debug.print("{s}:{d}:{d}: error: {s}\n", .{ file, @max(report.line, 1), @max(report.column, 1), message });
    } else std.debug.print("error: {s}\n", .{message});
    return 1;
}

fn list(init: std.process.Init, options: *Options) !u8 {
    const tenant = options.positional.items[0];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});
    const target = try std.fmt.allocPrint(init.gpa, "/api/functions/{s}", .{tenant});
    defer init.gpa.free(target);
    return send(init, options.server, .GET, target, null);
}

fn invoke(init: std.process.Init, options: *Options) !u8 {
    const tenant = options.positional.items[0];
    const name = options.positional.items[1];
    if (!functions.manifest.validTenantName(tenant) or !functions.manifest.validName(name)) return fail("invalid tenant or function name", .{});
    const event = if (options.positional.items.len == 3) options.positional.items[2] else "{}";
    const target = try std.fmt.allocPrint(init.gpa, "/fn/{s}/{s}{s}", .{ tenant, name, if (options.async_invoke) "/async" else "" });
    defer init.gpa.free(target);
    return send(init, options.server, .POST, target, event);
}

fn worker(init: std.process.Init, options: *Options) !u8 {
    const allocator = init.gpa;
    const tenant = options.positional.items[0];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});
    const action = options.worker_action.?;
    if (action == .list) {
        const target = try std.fmt.allocPrint(allocator, "/api/workers/{s}", .{tenant});
        defer allocator.free(target);
        return send(init, options.server, .GET, target, null);
    }
    const name = options.positional.items[1];
    if (!functions.manifest.validName(name)) return fail("worker names use lowercase letters, digits, '-' and '_' (at most 64)", .{});
    const suffix: []const u8 = switch (action) {
        .pause => "/pause",
        .@"resume" => "/resume",
        else => "",
    };
    const target = try std.fmt.allocPrint(allocator, "/api/workers/{s}/{s}{s}", .{ tenant, name, suffix });
    defer allocator.free(target);
    return switch (action) {
        .list => unreachable,
        .status => send(init, options.server, .GET, target, null),
        .pause, .@"resume" => send(init, options.server, .POST, target, null),
        .delete => send(init, options.server, .DELETE, target, null),
        .deploy => deployWorker(init, options, tenant, name, target),
    };
}

fn deployWorker(init: std.process.Init, options: *Options, tenant: []const u8, name: []const u8, target: []const u8) !u8 {
    const allocator = init.gpa;
    const spec_json = if (options.spec_path) |spec_path|
        std.Io.Dir.cwd().readFileAlloc(init.io, spec_path, allocator, .limited(64 * 1024)) catch |err| return fail("cannot read {s}: {s}", .{ spec_path, @errorName(err) })
    else blk: {
        const flags = options.worker;
        if (flags.cron != null) {
            if (flags.source != null or flags.topics.items.len != 0 or flags.qos != null or flags.client_id != null or flags.keepalive_s != null or flags.clean_session)
                return fail("--cron cannot be combined with MQTT options", .{});
        } else {
            if (flags.source == null) return fail("--source or --cron is required (or --spec)", .{});
            if (flags.topics.items.len == 0) return fail("at least one --topic is required", .{});
        }
        break :blk try buildSpec(allocator, options.worker.function orelse name, options.worker);
    };
    defer allocator.free(spec_json);
    // Checked before deploying anything, so a bad spec changes nothing.
    var spec = functions.worker.parse(allocator, spec_json) catch |err| return fail("invalid worker spec: {s}", .{specMessage(err)});
    defer spec.deinit();

    if (options.positional.items.len == 3) {
        options.flags.no_default_trigger = true;
        const deployed = try deployFunction(init, options, tenant, spec.function, options.positional.items[2]);
        if (deployed != 0) return deployed;
    }
    if (options.dry_run) {
        try printStdout(init.io, spec_json);
        return 0;
    }
    return send(init, options.server, .PUT, target, spec_json);
}

/// The worker spec the flags describe, as JSON.
pub fn buildSpec(allocator: std.mem.Allocator, function: []const u8, flags: WorkerFlags) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("function");
    try json.write(function);
    try json.objectField("source");
    try json.beginObject();
    if (flags.cron) |schedule| {
        try json.objectField("type");
        try json.write("cron");
        try json.objectField("schedule");
        try json.write(schedule);
        try json.endObject();
        try writeBatch(&json, flags);
        try json.endObject();
        return out.toOwnedSlice();
    }
    try json.objectField("type");
    try json.write("mqtt");
    try json.objectField("url");
    try json.write(flags.source orelse "");
    try json.objectField("topics");
    try json.write(flags.topics.items);
    if (flags.qos) |qos| {
        try json.objectField("qos");
        try json.write(qos);
    }
    if (flags.client_id) |client_id| {
        try json.objectField("client_id");
        try json.write(client_id);
    }
    if (flags.keepalive_s) |keepalive| {
        try json.objectField("keepalive_s");
        try json.write(keepalive);
    }
    if (flags.clean_session) {
        try json.objectField("clean_session");
        try json.write(true);
    }
    try json.endObject();
    try writeBatch(&json, flags);
    try json.endObject();
    return out.toOwnedSlice();
}

fn writeBatch(json: *std.json.Stringify, flags: WorkerFlags) !void {
    if (flags.max_messages != null or flags.max_wait_ms != null or flags.max_bytes != null) {
        try json.objectField("batch");
        try json.beginObject();
        inline for (.{ "max_messages", "max_wait_ms", "max_bytes" }) |field| {
            if (@field(flags, field)) |value| {
                try json.objectField(field);
                try json.write(value);
            }
        }
        try json.endObject();
    }
    if (flags.max_pending_batches) |pending| {
        try json.objectField("max_pending_batches");
        try json.write(pending);
    }
    if (flags.description) |description| {
        try json.objectField("description");
        try json.write(description);
    }
}

fn specMessage(err: functions.worker.Error) []const u8 {
    return switch (err) {
        error.InvalidSpec => "unknown fields or wrong types",
        error.InvalidFunction => "the function name is invalid",
        error.InvalidSource => "the source is invalid: check the url (mqtt://host[:port]), topic filters, qos, client ID and keepalive (5-3600), or the cron expression (5 fields or a macro, and it must be able to fire)",
        error.UnsupportedSource => "unsupported source: the types are mqtt (mqtt:// only) and cron",
        error.InvalidBatch => "a batch limit is out of range (batch 1-1000, max-wait-ms up to 60000, max-bytes 1024-524288, max-pending 1-10000)",
        else => @errorName(err),
    };
}

fn manifestMessage(err: functions.manifest.Error) []const u8 {
    return switch (err) {
        error.InvalidManifest => "unknown fields or wrong types",
        error.InvalidHandler => "the handler must be a JavaScript identifier",
        error.InvalidLimits => "a limit is out of range",
        error.InvalidTrigger => "a trigger is invalid (document ops are create, update, delete)",
        error.UnsupportedTrigger => "mqtt triggers are not supported yet",
        error.InvalidGrant => "a grant is invalid or duplicated (secret names are 1-64 of A-Z a-z 0-9 _ - . starting with a letter or digit; jwks URLs are https, or http on localhost)",
        else => @errorName(err),
    };
}

fn workflow(init: std.process.Init, options: *Options) !u8 {
    const allocator = init.gpa;
    const positional = options.positional.items;
    const tenant = positional[0];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});
    const action = options.workflow_action.?;
    if (action == .list) {
        const target = try std.fmt.allocPrint(allocator, "/api/workflows/{s}", .{tenant});
        defer allocator.free(target);
        return send(init, options.server, .GET, target, null);
    }
    const name = positional[1];
    if (!functions.manifest.validName(name)) return fail("invalid workflow name", .{});
    switch (action) {
        .list => unreachable,
        .deploy => {
            const path = positional[2];
            const definition = std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(max_source_bytes)) catch |err|
                return fail("cannot read {s}: {s}", .{ path, @errorName(err) });
            defer allocator.free(definition);
            if (!(std.json.validate(allocator, definition) catch false)) return fail("{s} is not JSON", .{path});
            const target = try std.fmt.allocPrint(allocator, "/api/workflows/{s}/{s}", .{ tenant, name });
            defer allocator.free(target);
            return send(init, options.server, .PUT, target, definition);
        },
        .start => {
            const input = if (positional.len == 3) positional[2] else "{}";
            if (!(std.json.validate(allocator, input) catch false)) return fail("the input must be JSON", .{});
            var body: std.Io.Writer.Allocating = .init(allocator);
            defer body.deinit();
            try body.writer.writeAll("{\"input\":");
            try body.writer.writeAll(input);
            if (options.run_id) |id| {
                try body.writer.writeAll(",\"runId\":");
                try std.json.Stringify.value(id, .{}, &body.writer);
            }
            try body.writer.writeByte('}');
            const target = try std.fmt.allocPrint(allocator, "/api/workflows/{s}/{s}/runs", .{ tenant, name });
            defer allocator.free(target);
            return send(init, options.server, .POST, target, body.written());
        },
        .runs => {
            var target: std.Io.Writer.Allocating = .init(allocator);
            defer target.deinit();
            try target.writer.print("/api/workflows/{s}/{s}/runs", .{ tenant, name });
            var separator: u8 = '?';
            if (options.run_status) |status| {
                try target.writer.print("{c}status={s}", .{ separator, status });
                separator = '&';
            }
            if (options.run_limit) |limit| {
                try target.writer.print("{c}limit={d}", .{ separator, limit });
                separator = '&';
            }
            if (options.run_before) |before| try target.writer.print("{c}before={s}", .{ separator, before });
            return send(init, options.server, .GET, target.written(), null);
        },
        .run, .cancel => {
            const run_id = positional[2];
            if (!functions.host.validRunId(run_id)) return fail("a run ID is 1-64 letters, digits, '-', '_' or '.'", .{});
            const target = try std.fmt.allocPrint(allocator, "/api/workflows/{s}/{s}/runs/{s}{s}", .{ tenant, name, run_id, if (action == .cancel) "/cancel" else "" });
            defer allocator.free(target);
            return send(init, options.server, if (action == .cancel) .POST else .GET, target, null);
        },
    }
}

fn secret(init: std.process.Init, options: *Options) !u8 {
    const allocator = init.gpa;
    const positional = options.positional.items;
    const tenant = positional[0];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});
    if (options.secret_action.? == .list) {
        const target = try std.fmt.allocPrint(allocator, "/api/secrets/{s}", .{tenant});
        defer allocator.free(target);
        return send(init, options.server, .GET, target, null);
    }
    const name = positional[1];
    if (!functions.runtime.validSecretName(name))
        return fail("secret names are 1-64 of A-Z a-z 0-9 _ - . starting with a letter or digit", .{});
    const target = try std.fmt.allocPrint(allocator, "/api/secrets/{s}/{s}", .{ tenant, name });
    defer allocator.free(target);
    if (options.secret_action.? == .delete) return send(init, options.server, .DELETE, target, null);

    const limit = functions.runtime.max_secret_value_bytes + 2;
    var owned: ?[]u8 = null;
    defer if (owned) |bytes| {
        std.crypto.secureZero(u8, bytes);
        allocator.free(bytes);
    };
    var value: []const u8 = undefined;
    if (options.from_file) |path| {
        owned = std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, .limited(limit)) catch |err|
            return fail("cannot read {s}: {s}", .{ path, @errorName(err) });
        value = trimNewline(owned.?);
    } else if (std.mem.eql(u8, positional[2], "-")) {
        var buffer: [4096]u8 = undefined;
        var stdin = std.Io.File.stdin().reader(init.io, &buffer);
        owned = stdin.interface.allocRemaining(allocator, .limited(limit)) catch |err|
            return fail("cannot read standard input: {s}", .{@errorName(err)});
        value = trimNewline(owned.?);
    } else value = positional[2];
    if (value.len == 0) return fail("the secret is empty", .{});
    if (value.len > functions.runtime.max_secret_value_bytes) return fail("the secret is over {d} bytes", .{functions.runtime.max_secret_value_bytes});
    if (!std.unicode.utf8ValidateSlice(value)) return fail("the secret must be UTF-8 text (base64-encode binary values)", .{});

    var body: std.Io.Writer.Allocating = .init(allocator);
    defer {
        std.crypto.secureZero(u8, body.writer.buffer);
        body.deinit();
    }
    try std.json.Stringify.value(.{ .value = value }, .{}, &body.writer);
    return send(init, options.server, .PUT, target, body.written());
}

fn asset(init: std.process.Init, options: *Options) !u8 {
    const allocator = init.gpa;
    const positional = options.positional.items;
    const tenant = positional[0];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});
    switch (options.asset_action.?) {
        .list => {
            const target = try std.fmt.allocPrint(allocator, "/api/assets/{s}", .{tenant});
            defer allocator.free(target);
            return send(init, options.server, .GET, target, null);
        },
        .delete => {
            const target = try std.fmt.allocPrint(allocator, "/api/assets/{s}/{s}", .{ tenant, std.mem.trim(u8, positional[1], "/") });
            defer allocator.free(target);
            return send(init, options.server, .DELETE, target, null);
        },
        .put => return putAssets(init, options, tenant, positional[1]),
    }
}

/// Hashes of the tenant's assets by path, to skip unchanged files.
fn remoteHashes(init: std.process.Init, arena: std.mem.Allocator, options: *Options, tenant: []const u8) !std.StringHashMapUnmanaged([]const u8) {
    var hashes: std.StringHashMapUnmanaged([]const u8) = .empty;
    const target = try std.fmt.allocPrint(arena, "/api/assets/{s}", .{tenant});
    var reply = try call(init, options.server, .GET, target, null, "application/json");
    defer reply.deinit(init.gpa);
    if (!reply.ok()) return hashes;
    const Listing = struct { assets: []const struct { path: []const u8, sha256: []const u8 } };
    const parsed = std.json.parseFromSliceLeaky(Listing, arena, reply.body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return hashes;
    for (parsed.assets) |item| try hashes.put(arena, item.path, item.sha256);
    return hashes;
}

fn putAssets(init: std.process.Init, options: *Options, tenant: []const u8, source: []const u8) !u8 {
    const io = init.io;
    var arena_state = std.heap.ArenaAllocator.init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prefix = options.prefix orelse "";

    // (local path, asset path) pairs.
    var files: std.ArrayList([2][]const u8) = .empty;
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(io, source, .{}) catch |err| return fail("cannot read {s}: {s}", .{ source, @errorName(err) });
    if (stat.kind == .directory) {
        var dir = cwd.openDir(io, source, .{ .iterate = true }) catch |err| return fail("cannot open {s}: {s}", .{ source, @errorName(err) });
        defer dir.close(io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            const relative = try std.mem.replaceOwned(u8, arena, entry.path, std.fs.path.sep_str, "/");
            const local = try std.fs.path.join(arena, &.{ source, entry.path });
            try files.append(arena, .{ local, relative });
        }
        std.mem.sort([2][]const u8, files.items, {}, struct {
            fn lessThan(_: void, a: [2][]const u8, b: [2][]const u8) bool {
                return std.mem.lessThan(u8, a[1], b[1]);
            }
        }.lessThan);
    } else {
        try files.append(arena, .{ source, std.fs.path.basename(source) });
    }

    var hashes = remoteHashes(init, arena, options, tenant) catch |err| return failCall(options.server, err);
    var uploaded: usize = 0;
    var unchanged: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    for (files.items) |file| {
        const path = if (prefix.len == 0) file[1] else try std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, file[1] });
        var hidden = false;
        var segments = std.mem.splitScalar(u8, path, '/');
        while (segments.next()) |segment| if (segment.len != 0 and segment[0] == '.') {
            hidden = true;
        };
        if (hidden) {
            skipped += 1;
            continue;
        }
        const bytes = cwd.readFileAlloc(io, file[0], init.gpa, .limited(64 * 1024 * 1024)) catch |err| {
            std.debug.print("error: cannot read {s}: {s}\n", .{ file[0], @errorName(err) });
            failed += 1;
            continue;
        };
        defer init.gpa.free(bytes);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (hashes.get(path)) |remote| if (std.mem.eql(u8, remote, &hex)) {
            unchanged += 1;
            continue;
        };
        const target = try std.fmt.allocPrint(arena, "/api/assets/{s}/{s}", .{ tenant, path });
        var reply = call(init, options.server, .PUT, target, bytes, "application/octet-stream") catch |err| return failCall(options.server, err);
        defer reply.deinit(init.gpa);
        if (reply.ok()) {
            uploaded += 1;
            try printStdout(io, try std.fmt.allocPrint(arena, "uploaded {s} ({d} bytes)", .{ path, bytes.len }));
        } else if (@backingInt(reply.status) == 400 and files.items.len > 1) {
            // A directory may hold files the server does not serve (README.md, .html).
            skipped += 1;
            std.debug.print("skipped {s}: not a path or type the server serves\n", .{path});
        } else {
            failed += 1;
            std.debug.print("{s}: ", .{path});
            reply.printError();
        }
    }
    try printStdout(io, try std.fmt.allocPrint(arena, "{d} uploaded, {d} unchanged, {d} skipped, {d} failed", .{ uploaded, unchanged, skipped, failed }));
    return if (failed == 0) 0 else 1;
}

/// Drop one trailing newline, which `echo` and editors add.
fn trimNewline(bytes: []const u8) []const u8 {
    if (std.mem.endsWith(u8, bytes, "\r\n")) return bytes[0 .. bytes.len - 2];
    if (std.mem.endsWith(u8, bytes, "\n")) return bytes[0 .. bytes.len - 1];
    return bytes;
}

fn stream(init: std.process.Init, options: *Options) !u8 {
    const allocator = init.gpa;
    const tenant = options.positional.items[0];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});
    switch (options.stream_action.?) {
        .list => {
            const target = try std.fmt.allocPrint(allocator, "/api/streams/{s}", .{tenant});
            defer allocator.free(target);
            return send(init, options.server, .GET, target, null);
        },
        .token => {
            const channels = options.positional.items[1..];
            for (channels) |channel| {
                if (!std.mem.eql(u8, channel, "*") and !functions.manifest.validStreamChannel(channel))
                    return fail("channel names are 1-64 of a-z 0-9 - _ . starting with a letter or digit, or *", .{});
            }
            var body: std.Io.Writer.Allocating = .init(allocator);
            defer body.deinit();
            try std.json.Stringify.value(.{ .channels = channels, .ttlSeconds = options.ttl_seconds orelse 3600, .send = options.stream_send }, .{}, &body.writer);
            const target = try std.fmt.allocPrint(allocator, "/api/stream-tokens/{s}", .{tenant});
            defer allocator.free(target);
            return send(init, options.server, .POST, target, body.written());
        },
    }
}

/// A status or trigger name, safe to put in a query string unencoded.
fn queryWord(value: []const u8) ![]const u8 {
    if (value.len == 0 or value.len > 64) return error.InvalidQueryWord;
    for (value) |byte| if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '_') return error.InvalidQueryWord;
    return value;
}

/// `tagline-fn logs`: invocation records (ADR-0012). Lists print oldest
/// first, like a log; `--follow` then asks for newer records every second.
fn logs(init: std.process.Init, options: *Options) !u8 {
    const allocator = init.gpa;
    const flags = options.logs;
    const tenant = options.positional.items[0];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});
    const function: ?[]const u8 = if (options.positional.items.len > 1) options.positional.items[1] else null;
    if (function) |name| if (!functions.manifest.validName(name)) return fail("invalid function name", .{});

    if (flags.id) |id| {
        const target = try std.fmt.allocPrint(allocator, "/api/invocations/{s}/{f}", .{ tenant, std.fmt.alt(std.Uri.Component{ .raw = id }, .formatEscaped) });
        defer allocator.free(target);
        if (flags.json) return send(init, options.server, .GET, target, null);
        var reply = call(init, options.server, .GET, target, null, "application/json") catch |err| return failCall(options.server, err);
        defer reply.deinit(allocator);
        if (!reply.ok()) {
            reply.printError();
            return 1;
        }
        const parsed = std.json.parseFromSlice(invocation_format.Record, allocator, reply.body, invocation_format.parse_options) catch return fail("unexpected reply: {s}", .{reply.body});
        defer parsed.deinit();
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try invocation_format.writeDetail(&out.writer, parsed.value);
        try printStdout(init.io, out.written());
        return 0;
    }

    var query: std.Io.Writer.Allocating = .init(allocator);
    defer query.deinit();
    const q = &query.writer;
    if (function) |name| try q.print("&function={s}", .{name});
    if (flags.failed) try q.writeAll("&status=failed");
    if (flags.status) |status| try q.print("&status={s}", .{status});
    if (flags.trigger) |trigger| try q.print("&trigger={s}", .{trigger});
    if (flags.trace) |trace_id| try q.print("&trace={s}", .{trace_id});

    var last_seq: i64 = 0;
    var target = try std.fmt.allocPrint(allocator, "/api/invocations/{s}?limit={d}{s}", .{ tenant, flags.limit orelse 20, query.written() });
    defer allocator.free(target);
    while (true) {
        var reply = call(init, options.server, .GET, target, null, "application/json") catch |err| return failCall(options.server, err);
        defer reply.deinit(allocator);
        if (!reply.ok()) {
            reply.printError();
            return 1;
        }
        const parsed = std.json.parseFromSlice(invocation_format.Page, allocator, reply.body, invocation_format.parse_options) catch return fail("unexpected reply: {s}", .{reply.body});
        defer parsed.deinit();
        const records = parsed.value.invocations;
        // The first page comes newest first; later ones (after=) oldest first.
        const newest_first = last_seq == 0;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        for (0..records.len) |i| {
            const record = records[if (newest_first) records.len - 1 - i else i];
            if (flags.json) {
                try std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, &out.writer);
                try out.writer.writeAll("\n");
            } else try invocation_format.writeSummary(&out.writer, record);
            last_seq = @max(last_seq, record.seq);
        }
        if (out.written().len > 0) try printStdout(init.io, out.written());
        if (!flags.follow) return 0;
        if (last_seq == 0) last_seq = -1; // nothing yet: follow from the start
        try init.io.sleep(.fromMilliseconds(1000), .awake);
        const next = try std.fmt.allocPrint(allocator, "/api/invocations/{s}?limit=200&after={d}{s}", .{ tenant, @max(last_seq, 0), query.written() });
        allocator.free(target);
        target = next;
    }
}

/// What `replay` runs, from an invocation record and the version it ran.
const Replay = struct {
    arena: std.heap.ArenaAllocator,
    function: []const u8,
    version: i64,
    trigger: []const u8,
    attempt: i64,
    status: []const u8,
    trace_id: ?[]const u8,
    /// Null when the record has no captured event.
    event_json: ?[]const u8,
    manifest_json: []const u8,
    source: []const u8,

    fn deinit(self: *Replay) void {
        self.arena.deinit();
    }

    /// Take the manifest and source from the version's JSON; a function of
    /// several files becomes a bundle again.
    fn addVersion(self: *Replay, version_body: []const u8) !void {
        const a = self.arena.allocator();
        const version = try std.json.parseFromSliceLeaky(struct {
            manifest: std.json.Value,
            source: []const u8,
            entry: ?[]const u8 = null,
            modules: ?std.json.ArrayHashMap([]const u8) = null,
        }, a, version_body, verbatim);
        self.manifest_json = try std.json.Stringify.valueAlloc(a, version.manifest, .{});
        self.source = version.source;
        const entry = version.entry orelse return;
        const modules = version.modules orelse return;
        var files: std.ArrayList(functions.bundle.File) = .empty;
        try files.append(a, .{ .path = entry, .source = version.source });
        var entries = modules.map.iterator();
        while (entries.next()) |module| try files.append(a, .{ .path = module.key_ptr.*, .source = module.value_ptr.* });
        self.source = try functions.bundle.encode(a, entry, files.items);
    }
};

/// Numbers stay as written, so the event runs as it was captured.
const verbatim: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always, .parse_numbers = false };

/// The record's part of a replay; the version is fetched with `addVersion`.
fn replayOf(allocator: std.mem.Allocator, record_body: []const u8) !Replay {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const record = try std.json.parseFromSliceLeaky(struct {
        function: []const u8,
        version: i64,
        trigger: []const u8 = "cli",
        attempt: i64 = 1,
        status: []const u8 = "",
        traceId: ?[]const u8 = null,
        event: ?std.json.Value = null,
    }, a, record_body, verbatim);
    return .{
        .arena = arena,
        .function = record.function,
        .version = record.version,
        .trigger = record.trigger,
        .attempt = record.attempt,
        .status = record.status,
        .trace_id = record.traceId,
        .event_json = if (record.event) |event| try std.json.Stringify.valueAlloc(a, event, .{}) else null,
        .manifest_json = "",
        .source = "",
    };
}

/// `tagline-fn replay`: run a captured event against the version that
/// handled it, on this machine with `--trace` (ADR-0012 Replay). Storage
/// calls go to `--data` (an empty in-memory store without it), never to the
/// server.
fn replay(init: std.process.Init, options: *Options) !u8 {
    const allocator = init.gpa;
    const tenant = options.positional.items[0];
    const id = options.positional.items[1];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});

    const record_target = try std.fmt.allocPrint(allocator, "/api/invocations/{s}/{f}", .{ tenant, std.fmt.alt(std.Uri.Component{ .raw = id }, .formatEscaped) });
    defer allocator.free(record_target);
    var record_reply = call(init, options.server, .GET, record_target, null, "application/json") catch |err| return failCall(options.server, err);
    defer record_reply.deinit(allocator);
    if (!record_reply.ok()) {
        record_reply.printError();
        return 1;
    }
    var plan = replayOf(allocator, record_reply.body) catch return fail("unexpected reply: {s}", .{record_reply.body});
    defer plan.deinit();
    const event_json = plan.event_json orelse return fail(
        "invocation {s} has no captured event: deploy {s} with --capture-events, and replay within 24 hours",
        .{ id, plan.function },
    );

    const version_target = try std.fmt.allocPrint(allocator, "/api/functions/{s}/{s}/versions/{d}", .{ tenant, plan.function, plan.version });
    defer allocator.free(version_target);
    var version_reply = call(init, options.server, .GET, version_target, null, "application/json") catch |err| return failCall(options.server, err);
    defer version_reply.deinit(allocator);
    if (!version_reply.ok()) {
        version_reply.printError();
        return 1;
    }
    plan.addVersion(version_reply.body) catch return fail("unexpected reply: {s}", .{version_reply.body});

    std.debug.print("[replay] {s}  {s}@{d}  {s}  attempt {d}: {s}; running locally{s}\n", .{
        id,                                                                               plan.function, plan.version, plan.trigger, plan.attempt, plan.status,
        if (options.replay_data == null) " against an empty store (pass --data)" else "",
    });
    const filename = try std.fmt.allocPrint(allocator, "{s}.js", .{plan.function});
    defer allocator.free(filename);
    // Without --data, an empty in-memory store, so storage calls work.
    var run_options = local_run.Options{ .path = filename, .tenant = tenant, .data = options.replay_data orelse ":memory:", .trace = true, .secrets = options.replay_secrets };
    return local_run.run(allocator, init.io, &run_options, .{
        .source = plan.source,
        .filename = filename,
        .function_name = plan.function,
        .event_json = event_json,
        .manifest_json = plan.manifest_json,
        .manifest_name = version_target,
        .trigger = plan.trigger,
        .version = plan.version,
        .trace_id = plan.trace_id,
    });
}

/// `tagline-fn debug <tenant> [function] [event-json]`: positional
/// `function` and `event`, and which combinations make a target.
fn checkDebugArgs(options: *const Options) !void {
    const positional = options.positional.items;
    const function: ?[]const u8 = if (positional.len >= 2) positional[1] else null;
    const event: ?[]const u8 = if (positional.len == 3) positional[2] else null;
    if (function) |name| if (!functions.manifest.validName(name)) return error.InvalidName;
    if (function != null and options.debug.worker != null) return error.FunctionAndWorker;
    if (function == null and options.debug.worker == null and options.debug.invocation == null) return error.NoDebugTarget;
    if (event != null and options.debug.invocation != null) return error.EventAndInvocation;
}

/// The body of `POST /api/debug/:tenant`. `event_json` must be JSON.
pub fn debugRequest(allocator: std.mem.Allocator, function: ?[]const u8, event_json: ?[]const u8, flags: DebugFlags) ![]u8 {
    if (event_json) |event| {
        if (!(std.json.validate(allocator, event) catch false)) return error.InvalidEvent;
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    if (function) |name| {
        try json.objectField("function");
        try json.write(name);
    }
    if (flags.worker) |name| {
        try json.objectField("worker");
        try json.write(name);
    }
    if (flags.version) |number| {
        try json.objectField("version");
        try json.write(number);
    }
    if (flags.invocation) |id| {
        try json.objectField("invocationId");
        try json.write(id);
    }
    if (flags.source_url) |url| {
        try json.objectField("sourceUrl");
        try json.write(url);
    }
    if (event_json) |event| {
        try json.objectField("event");
        try json.beginWriteRaw();
        try json.writer.writeAll(event);
        json.endWriteRaw();
    }
    try json.endObject();
    return out.toOwnedSlice();
}

/// `file://` and an absolute path, percent-encoded as editors write it.
pub fn fileUrl(allocator: std.mem.Allocator, absolute: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeAll("file://");
    try std.Uri.Component.percentEncode(&out.writer, absolute, isPathChar);
    return out.toOwnedSlice();
}

fn isPathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~/!$&'()*+,;=:@", c) != null;
}

pub const DebugSession = struct {
    session: []const u8,
    websocketUrl: []const u8,
    devtoolsUrl: []const u8,
    expiresAtMs: i64,
};

/// What `tagline-fn debug` prints: how to attach Chrome DevTools and VS
/// Code to the session.
pub fn writeDebugInstructions(allocator: std.mem.Allocator, w: *std.Io.Writer, tenant: []const u8, label: []const u8, session: DebugSession) !void {
    const expires_s: u64 = @intCast(@max(0, @divFloor(session.expiresAtMs, 1000)));
    const day_seconds = std.time.epoch.EpochSeconds{ .secs = expires_s };
    const time = day_seconds.getDaySeconds();
    try w.print("Debug session {s} for {s}/{s}, until {d:0>2}:{d:0>2}:{d:0>2} UTC. Its URL admits one connection.\n\n", .{
        session.session, tenant, label, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
    try w.print("Chrome: paste into the address bar\n  {s}\n\n", .{session.devtoolsUrl});
    try w.writeAll("VS Code: add to \"configurations\" in .vscode/launch.json, then start it\n");
    var json: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    const name = try std.fmt.allocPrint(allocator, "tagline {s}/{s}", .{ tenant, label });
    defer allocator.free(name);
    try json.write(.{
        .type = "node",
        .request = "attach",
        .name = name,
        .websocketAddress = session.websocketUrl,
        .continueOnAttach = true,
    });
    try w.print("\n\nWebSocket (any CDP client): {s}\n", .{session.websocketUrl});
}

/// `tagline-fn debug`: create a debug session (ADR-0013) and print how to
/// attach to it.
fn debug(init: std.process.Init, options: *Options) !u8 {
    const allocator = init.gpa;
    const positional = options.positional.items;
    const tenant = positional[0];
    if (!functions.manifest.validTenantName(tenant)) return fail("invalid tenant name", .{});
    const function: ?[]const u8 = if (positional.len >= 2) positional[1] else null;
    const event: ?[]const u8 = if (positional.len == 3) positional[2] else null;
    var source_url: ?[]u8 = null;
    defer if (source_url) |url| allocator.free(url);
    if (options.debug_source) |path| {
        const absolute = std.Io.Dir.cwd().realPathFileAlloc(init.io, path, allocator) catch |err| return fail("--source {s}: {s}", .{ path, @errorName(err) });
        defer allocator.free(absolute);
        source_url = try fileUrl(allocator, absolute);
        options.debug.source_url = source_url;
    }
    const body = debugRequest(allocator, function, event, options.debug) catch |err| return fail("{s}", .{argumentMessage(err)});
    defer allocator.free(body);
    const target = try std.fmt.allocPrint(allocator, "/api/debug/{s}", .{tenant});
    defer allocator.free(target);
    var reply = call(init, options.server, .POST, target, body, "application/json") catch |err| return failCall(options.server, err);
    defer reply.deinit(allocator);
    if (!reply.ok()) {
        reply.printError();
        return 1;
    }
    if (options.debug.json) {
        try printStdout(init.io, reply.body);
        return 0;
    }
    const parsed = std.json.parseFromSlice(DebugSession, allocator, reply.body, .{ .ignore_unknown_fields = true }) catch return fail("unexpected reply: {s}", .{reply.body});
    defer parsed.deinit();
    const label = function orelse options.debug.worker orelse options.debug.invocation.?;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeDebugInstructions(allocator, &out.writer, tenant, label, parsed.value);
    try printStdout(init.io, out.written());
    return 0;
}

/// Send one request; print the response body on stdout for 2xx (exit 0),
/// on stderr with the status otherwise (exit 1).
fn send(init: std.process.Init, server: Server, method: std.http.Method, target: []const u8, body: ?[]const u8) !u8 {
    var reply = call(init, server, method, target, body, "application/json") catch |err| return failCall(server, err);
    defer reply.deinit(init.gpa);
    if (reply.ok()) {
        try printStdout(init.io, reply.body);
        return 0;
    }
    reply.printError();
    return 1;
}

const Reply = struct {
    status: std.http.Status,
    body: []u8,

    fn ok(self: Reply) bool {
        const code = @backingInt(self.status);
        return code >= 200 and code < 300;
    }

    fn printError(self: Reply) void {
        std.debug.print("error: {d} {s}\n{s}\n", .{ @backingInt(self.status), self.status.phrase() orelse "", self.body });
    }

    fn deinit(self: *Reply, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
    }
};

fn failCall(server: Server, err: anyerror) u8 {
    return switch (err) {
        error.NoUser => fail("no admin user: set TAGLINE_ADMIN_USER or pass --user", .{}),
        error.NoPassword => fail("no admin password: set TAGLINE_ADMIN_PASS or pass --password", .{}),
        else => fail("cannot reach {s}: {s}", .{ server.url, @errorName(err) }),
    };
}

/// One request with admin credentials; the reply's body is owned by the caller.
fn call(init: std.process.Init, server: Server, method: std.http.Method, target: []const u8, body: ?[]const u8, content_type: []const u8) !Reply {
    const allocator = init.gpa;
    const user = server.user orelse return error.NoUser;
    const password = server.password orelse return error.NoPassword;
    const authorization = try basicAuthorization(allocator, user, password);
    defer allocator.free(authorization);
    const url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ std.mem.trimEnd(u8, server.url, "/"), target });
    defer allocator.free(url);

    var client: std.http.Client = .{ .allocator = allocator, .io = init.io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(allocator);
    defer response.deinit();
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = body,
        .keep_alive = false,
        .headers = .{
            .authorization = .{ .override = authorization },
            .content_type = .{ .override = content_type },
        },
        .response_writer = &response.writer,
    });
    return .{ .status = result.status, .body = try response.toOwnedSlice() };
}

pub fn basicAuthorization(allocator: std.mem.Allocator, user: []const u8, password: []const u8) ![]u8 {
    const credentials = try std.fmt.allocPrint(allocator, "{s}:{s}", .{ user, password });
    defer allocator.free(credentials);
    const encoder = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, "Basic ".len + encoder.calcSize(credentials.len));
    @memcpy(out[0.."Basic ".len], "Basic ");
    _ = encoder.encode(out["Basic ".len..], credentials);
    return out;
}

fn printStdout(io: std.Io, text: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("{s}\n", .{std.mem.trimEnd(u8, text, "\n")});
    try stdout.interface.flush();
}

test {
    _ = invocation_format;
}

fn fail(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("error: " ++ format ++ "\n", args);
    return 1;
}

test "flags build a manifest the parser accepts" {
    const allocator = std.testing.allocator;
    var flags = ManifestFlags{ .handler = "main", .description = "Takes orders", .http = true, .kv = "rw", .timeout_ms = 2000, .log_level = .debug };
    defer flags.deinit(allocator);
    try flags.every.append(allocator, 60);
    try flags.on.append(allocator, "orders:create,update");
    try flags.on.append(allocator, "*");
    try flags.documents.append(allocator, "orders=rw");
    try flags.documents.append(allocator, "*=r");
    try flags.publish.append(allocator, "function:audit");
    try flags.workflows.append(allocator, "orders");
    const json = try buildManifest(allocator, flags);
    defer allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"handler\":\"main\",\"description\":\"Takes orders\",\"limits\":{\"timeout_ms\":2000},\"log_level\":\"debug\",\"triggers\":[{\"type\":\"http\"},{\"type\":\"schedule\",\"every_seconds\":60}," ++
            "{\"type\":\"document\",\"collection\":\"orders\",\"ops\":[\"create\",\"update\"]},{\"type\":\"document\",\"collection\":\"*\"}]," ++
            "\"grants\":{\"kv\":{\"read\":true,\"write\":true},\"documents\":{\"orders\":[\"read\",\"write\"],\"*\":[\"read\"]},\"publish\":[\"function:audit\"],\"workflows\":[\"orders\"]}}",
        json,
    );
    var manifest = try functions.manifest.parse(allocator, json);
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 4), manifest.triggers.len);
    try std.testing.expectEqualStrings("orders", manifest.workflows[0]);
    try std.testing.expect(manifest.kv_write);
    const canonical = try manifest.canonicalJson(allocator);
    defer allocator.free(canonical);
    try std.testing.expect(std.mem.find(u8, canonical, "\"description\":\"Takes orders\"") != null);

    // No trigger flags: the server's default, an HTTP trigger.
    var empty = ManifestFlags{};
    const minimal = try buildManifest(allocator, empty);
    defer allocator.free(minimal);
    try std.testing.expectEqualStrings("{\"grants\":{}}", minimal);
    empty.deinit(allocator);

    var bad = ManifestFlags{};
    defer bad.deinit(allocator);
    try bad.documents.append(allocator, "orders");
    try std.testing.expectError(error.InvalidDocumentGrant, buildManifest(allocator, bad));
}

test "--request and --public build an http trigger" {
    const allocator = std.testing.allocator;
    var flags = ManifestFlags{ .http_request = true, .public = true };
    defer flags.deinit(allocator);
    const json = try buildManifest(allocator, flags);
    defer allocator.free(json);
    try std.testing.expectEqualStrings("{\"triggers\":[{\"type\":\"http\",\"event\":\"request\",\"auth\":\"none\"}],\"grants\":{}}", json);
    var manifest = try functions.manifest.parse(allocator, json);
    defer manifest.deinit();
    try std.testing.expectEqual(functions.manifest.HttpTrigger{ .event = .request, .auth = .none }, manifest.httpTrigger().?);

    var only_public = ManifestFlags{ .public = true };
    defer only_public.deinit(allocator);
    const public_json = try buildManifest(allocator, only_public);
    defer allocator.free(public_json);
    try std.testing.expectEqualStrings("{\"triggers\":[{\"type\":\"http\",\"auth\":\"none\"}],\"grants\":{}}", public_json);
}

test "--secret and --jwks build grants the parser accepts" {
    const allocator = std.testing.allocator;
    var flags = ManifestFlags{ .http_request = true };
    defer flags.deinit(allocator);
    try flags.secrets.append(allocator, "jwt-key");
    try flags.jwks.append(allocator, "https://idp.example/.well-known/jwks.json");
    const json = try buildManifest(allocator, flags);
    defer allocator.free(json);
    try std.testing.expectEqualStrings("{\"triggers\":[{\"type\":\"http\",\"event\":\"request\"}],\"grants\":" ++
        "{\"secrets\":[\"jwt-key\"],\"jwks\":[\"https://idp.example/.well-known/jwks.json\"]}}", json);
    var manifest = try functions.manifest.parse(allocator, json);
    defer manifest.deinit();
    try std.testing.expect(manifest.grants().allowsSecret("jwt-key"));
    try std.testing.expect(manifest.grants().allowsKeySet("https://idp.example/.well-known/jwks.json"));
    try std.testing.expectEqualStrings("a", trimNewline("a\n"));
    try std.testing.expectEqualStrings("a\n", trimNewline("a\n\r\n"));
}

test "--on-stream builds stream triggers" {
    const allocator = std.testing.allocator;
    var flags = ManifestFlags{};
    defer flags.deinit(allocator);
    try flags.on_stream.append(allocator, "chat");
    try flags.on_stream.append(allocator, "*:connect,disconnect");
    try flags.publish.append(allocator, "stream:chat");
    const json = try buildManifest(allocator, flags);
    defer allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"triggers\":[{\"type\":\"stream\",\"channel\":\"chat\"},{\"type\":\"stream\",\"channel\":\"*\",\"events\":[\"connect\",\"disconnect\"]}],\"grants\":{\"publish\":[\"stream:chat\"]}}",
        json,
    );
    var manifest = try functions.manifest.parse(allocator, json);
    defer manifest.deinit();
    try std.testing.expect(manifest.triggers[1].stream.matches("x", .connect));

    var bad = ManifestFlags{};
    defer bad.deinit(allocator);
    try bad.on_stream.append(allocator, "chat:close");
    try std.testing.expectError(error.InvalidStreamTrigger, buildManifest(allocator, bad));
}

test "--on names a collection, one document, or an id prefix" {
    const allocator = std.testing.allocator;
    var flags = ManifestFlags{};
    defer flags.deinit(allocator);
    try flags.on.append(allocator, "settings/global:update");
    try flags.on.append(allocator, "devices/sensor-*");
    try flags.on.append(allocator, "jobs/run:42");
    try flags.on.append(allocator, "jobs/run:42:delete");
    const json = try buildManifest(allocator, flags);
    defer allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"triggers\":[{\"type\":\"document\",\"collection\":\"settings\",\"id\":\"global\",\"ops\":[\"update\"]}," ++
            "{\"type\":\"document\",\"collection\":\"devices\",\"id_prefix\":\"sensor-\"}," ++
            "{\"type\":\"document\",\"collection\":\"jobs\",\"id\":\"run:42\"}," ++
            "{\"type\":\"document\",\"collection\":\"jobs\",\"id\":\"run:42\",\"ops\":[\"delete\"]}],\"grants\":{}}",
        json,
    );
    var manifest = try functions.manifest.parse(allocator, json);
    defer manifest.deinit();
    try std.testing.expect(manifest.triggers[1].document.matches("devices", "sensor-9", .create));

    for ([_][]const u8{ "", "/x", "c/", "c/*", "c:", "c:upsert" }) |spec| {
        try std.testing.expectError(error.InvalidDocumentTrigger, parseOn(spec));
    }
}

test "worker flags build a spec the parser accepts" {
    const allocator = std.testing.allocator;
    var flags = WorkerFlags{ .source = "mqtt://broker:1884", .qos = 0, .clean_session = true, .max_messages = 10 };
    defer flags.deinit(allocator);
    try flags.topics.append(allocator, "sensors/+/telemetry");
    const json = try buildSpec(allocator, "ingest", flags);
    defer allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"function\":\"ingest\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://broker:1884\",\"topics\":[\"sensors/+/telemetry\"],\"qos\":0,\"clean_session\":true},\"batch\":{\"max_messages\":10}}",
        json,
    );
    var spec = try functions.worker.parse(allocator, json);
    defer spec.deinit();
    try std.testing.expectEqual(@as(u16, 1884), spec.source.mqtt.port);

    const cron_flags = WorkerFlags{ .cron = "0 3 * * mon-fri", .description = "Nightly" };
    const cron_json = try buildSpec(allocator, "report", cron_flags);
    defer allocator.free(cron_json);
    try std.testing.expectEqualStrings("{\"function\":\"report\",\"source\":{\"type\":\"cron\",\"schedule\":\"0 3 * * mon-fri\"},\"description\":\"Nightly\"}", cron_json);
    var cron_spec = try functions.worker.parse(allocator, cron_json);
    defer cron_spec.deinit();

    // A worker's own function gets no trigger unless one is asked for.
    const manifest = try buildManifest(allocator, .{ .no_default_trigger = true });
    defer allocator.free(manifest);
    try std.testing.expectEqualStrings("{\"triggers\":[],\"grants\":{}}", manifest);

    // --no-trigger is the same for a workflow's task, and excludes triggers.
    const task = try buildManifest(allocator, .{ .no_trigger = true });
    defer allocator.free(task);
    try std.testing.expectEqualStrings("{\"triggers\":[],\"grants\":{}}", task);
    try std.testing.expectError(error.TriggerAndNoTrigger, buildManifest(allocator, .{ .no_trigger = true, .http = true }));
}

test "basic authorization header" {
    const header = try basicAuthorization(std.testing.allocator, "admin", "secret");
    defer std.testing.allocator.free(header);
    try std.testing.expectEqualStrings("Basic YWRtaW46c2VjcmV0", header);
}

test "a replay takes the captured event and the version's manifest and source" {
    const allocator = std.testing.allocator;
    var plan = try replayOf(allocator,
        \\{"seq":3,"id":"abc","function":"pay","version":2,"trigger":"http","attempt":1,"status":"exception",
        \\ "traceId":"4bf92f3577b34da6a3ce929d0e0e4736","event":{"n":12345678901234567890,"password":"[redacted]"},"logs":[]}
    );
    defer plan.deinit();
    try std.testing.expectEqualStrings("{\"n\":12345678901234567890,\"password\":\"[redacted]\"}", plan.event_json.?);
    try plan.addVersion("{\"tenant\":\"acme\",\"name\":\"pay\",\"version\":2,\"manifest\":{\"handler\":\"main\",\"limits\":{\"timeout_ms\":2000}},\"source\":\"export const main = () => 1;\"}");
    try std.testing.expectEqualStrings("{\"handler\":\"main\",\"limits\":{\"timeout_ms\":2000}}", plan.manifest_json);
    try std.testing.expectEqualStrings("export const main = () => 1;", plan.source);
    try std.testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", plan.trace_id.?);

    var uncaptured = try replayOf(allocator, "{\"function\":\"pay\",\"version\":1}");
    defer uncaptured.deinit();
    try std.testing.expect(uncaptured.event_json == null);
}

test "replay: a function of several files runs as its bundle" {
    const allocator = std.testing.allocator;
    var plan = try replayOf(allocator, "{\"function\":\"todos\",\"version\":3,\"event\":{}}");
    defer plan.deinit();
    try plan.addVersion("{\"manifest\":{},\"source\":\"import { v } from './lib/v.js'; export const handler = () => v;\",\"entry\":\"./todo.js\",\"modules\":{\"./lib/v.js\":\"export const v = 1;\"}}");
    var bundle = try functions.bundle.parse(allocator, plan.source);
    defer bundle.deinit();
    try std.testing.expectEqualStrings("./todo.js", bundle.entry);
    try std.testing.expectEqualStrings("export const v = 1;", bundle.get("./lib/v.js").?);
}

test "debug arguments make a session request" {
    const allocator = std.testing.allocator;
    const body = try debugRequest(allocator, "calc", "{\"n\": 4}", .{ .version = 2 });
    defer allocator.free(body);
    try std.testing.expectEqualStrings("{\"function\":\"calc\",\"version\":2,\"event\":{\"n\": 4}}", body);
    const replayed = try debugRequest(allocator, null, null, .{ .invocation = "debug:\"x", .worker = "nightly" });
    defer allocator.free(replayed);
    try std.testing.expectEqualStrings("{\"worker\":\"nightly\",\"invocationId\":\"debug:\\\"x\"}", replayed);
    try std.testing.expectError(error.InvalidEvent, debugRequest(allocator, "calc", "{n:", .{}));
    const mapped = try debugRequest(allocator, "calc", null, .{ .source_url = "file:///work/my%20app/calc.js" });
    defer allocator.free(mapped);
    try std.testing.expectEqualStrings("{\"function\":\"calc\",\"sourceUrl\":\"file:///work/my%20app/calc.js\"}", mapped);
    const url = try fileUrl(allocator, "/work/my app/calc.js");
    defer allocator.free(url);
    try std.testing.expectEqualStrings("file:///work/my%20app/calc.js", url);

    var options = Options{};
    defer options.deinit(allocator);
    try options.positional.append(allocator, "acme");
    try std.testing.expectError(error.NoDebugTarget, checkDebugArgs(&options));
    options.debug.invocation = "abc";
    try checkDebugArgs(&options);
    try options.positional.append(allocator, "calc");
    try options.positional.append(allocator, "{}");
    try std.testing.expectError(error.EventAndInvocation, checkDebugArgs(&options));
    options.debug.invocation = null;
    try checkDebugArgs(&options);
    options.debug.worker = "nightly";
    try std.testing.expectError(error.FunctionAndWorker, checkDebugArgs(&options));
    options.debug.worker = null;
    options.positional.items[1] = "Calc";
    try std.testing.expectError(error.InvalidName, checkDebugArgs(&options));
}

test "debug prints a DevTools URL and a VS Code attach entry" {
    const allocator = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeDebugInstructions(allocator, &out.writer, "acme", "calc", .{
        .session = "0123",
        .websocketUrl = "ws://127.0.0.1:9080/debug/acme/0123?token=ab",
        .devtoolsUrl = "devtools://devtools/bundled/js_app.html?v8only=true&ws=127.0.0.1:9080/debug/acme/0123%3Ftoken%3Dab",
        .expiresAtMs = 1_797_240_931_796,
    });
    try std.testing.expectEqualStrings(
        \\Debug session 0123 for acme/calc, until 09:35:31 UTC. Its URL admits one connection.
        \\
        \\Chrome: paste into the address bar
        \\  devtools://devtools/bundled/js_app.html?v8only=true&ws=127.0.0.1:9080/debug/acme/0123%3Ftoken%3Dab
        \\
        \\VS Code: add to "configurations" in .vscode/launch.json, then start it
        \\{
        \\  "type": "node",
        \\  "request": "attach",
        \\  "name": "tagline acme/calc",
        \\  "websocketAddress": "ws://127.0.0.1:9080/debug/acme/0123?token=ab",
        \\  "continueOnAttach": true
        \\}
        \\
        \\WebSocket (any CDP client): ws://127.0.0.1:9080/debug/acme/0123?token=ab
        \\
    , out.written());
}
