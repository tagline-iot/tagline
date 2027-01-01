// A network server of its own for a test, with a gateway and devices that
// talk to it over UDP (the Semtech protocol). Every key here is invented.
// TAGLINE_BIN names the program (`make tagline-lns-e2e` builds and sets it).
import { Database } from "bun:sqlite";
import { createCipheriv } from "node:crypto";
import { chmodSync, mkdtempSync, openSync, readFileSync, rmSync } from "node:fs";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

const BIN = process.env.TAGLINE_BIN ?? join(import.meta.dir, "../../../../zig-out/bin/tagline");

/** The first two gateways can be reached; the third only sends uplinks. */
export const [NEAR, FAR, UNREACHABLE] = ["00000000000000b1", "00000000000000b2", "00000000000000b3"];

const NETWORK_KEY = Buffer.alloc(16, 0x11);
const APPLICATION_KEY = Buffer.alloc(16, 0x22);
const UPLINK = 0;
const DOWNLINK = 1;
const PUSH_DATA = 0;
const PULL_DATA = 2;
const PULL_RESP = 3;
const PULL_ACK = 4;
const TX_ACK = 5;

const encrypt = (key, block) => {
    const cipher = createCipheriv("aes-128-ecb", key, null).setAutoPadding(false);
    return Buffer.concat([cipher.update(block), cipher.final()]);
};

const xor = (a, b) => Buffer.from(a.map((byte, i) => byte ^ b[i]));

const double = (block) => {
    const out = Buffer.alloc(16);
    for (let i = 0; i < 16; i += 1) out[i] = (block[i] << 1) | (i < 15 ? block[i + 1] >> 7 : 0);
    if (block[0] & 0x80) out[15] ^= 0x87;
    return out;
};

const cmac = (key, message) => {
    const whole = double(encrypt(key, Buffer.alloc(16)));
    const blocks = Math.max(1, Math.ceil(message.length / 16));
    const tail = message.subarray((blocks - 1) * 16);
    const last = Buffer.alloc(16);
    tail.copy(last);
    if (tail.length < 16) last[tail.length] = 0x80;
    let state = Buffer.alloc(16);
    for (let i = 0; i < blocks - 1; i += 1) {
        state = encrypt(key, xor(state, message.subarray(i * 16, i * 16 + 16)));
    }
    return encrypt(key, xor(state, xor(last, tail.length < 16 ? double(whole) : whole)));
};

const block = (type, direction, address, counter, last) => {
    const out = Buffer.alloc(16);
    out[0] = type;
    out[5] = direction;
    out.writeUInt32LE(address, 6);
    out.writeUInt32LE(counter, 10);
    out[15] = last;
    return out;
};

const crypt = (direction, address, counter, payload) => {
    const out = Buffer.from(payload);
    for (let i = 0; i < out.length; i += 16) {
        const stream = encrypt(APPLICATION_KEY, block(1, direction, address, counter, i / 16 + 1));
        for (let j = i; j < Math.min(i + 16, out.length); j += 1) out[j] ^= stream[j - i];
    }
    return out;
};

const mic = (direction, address, counter, message) =>
    cmac(NETWORK_KEY, Buffer.concat([block(0x49, direction, address, counter, message.length), message])).subarray(0, 4);

const decode = (phy) => {
    const address = phy.readUInt32LE(1);
    const counter = phy.readUInt16LE(6);
    const message = phy.subarray(0, -4);
    const options = phy[5] & 15;
    return {
        address,
        counter,
        options: phy.subarray(8, 8 + options).toString("hex"),
        ack: (phy[5] & 0x20) !== 0,
        text: crypt(DOWNLINK, address, counter, message.subarray(9 + options)).toString(),
        authentic: mic(DOWNLINK, address, counter, message).equals(phy.subarray(-4)),
    };
};

/** A Thrift binary struct of the fields `{ id: value }`, each a value of `thrift`. */
const struct = (fields) => {
    const parts = Object.entries(fields).map(([id, { type, bytes }]) => Buffer.concat([Buffer.from([type, id >> 8, id & 255]), bytes]));
    return { type: 12, bytes: Buffer.concat([...parts, Buffer.alloc(1)]) };
};
const int32 = (value) => {
    const out = Buffer.alloc(4);
    out.writeInt32BE(value);
    return out;
};
const int64 = (value) => {
    const out = Buffer.alloc(8);
    out.writeBigInt64BE(BigInt(value));
    return out;
};
/** Values of a Thrift call. */
export const thrift = {
    bool: (value) => ({ type: 2, bytes: Buffer.from([value ? 1 : 0]) }),
    i32: (value) => ({ type: 8, bytes: int32(value) }),
    i64: (value) => ({ type: 10, bytes: int64(value) }),
    /** Text or bytes. */
    string: (value) => ({ type: 11, bytes: Buffer.concat([int32(Buffer.byteLength(value)), Buffer.from(value)]) }),
    struct,
    list: (items) => ({ type: 15, bytes: Buffer.concat([Buffer.from([items[0].type]), int32(items.length), ...items.map(({ bytes }) => bytes)]) }),
};

/** Reads a value: a struct becomes `{ id: value }`, a string a Buffer. */
const read = (type, input) => {
    const take = (length) => input.bytes.subarray(input.at, (input.at += length));
    if (type === 2) return take(1)[0] !== 0;
    if (type === 4) return take(8).readDoubleBE();
    if (type === 8) return take(4).readInt32BE();
    if (type === 10) return Number(take(8).readBigInt64BE());
    if (type === 11) return take(take(4).readInt32BE());
    if (type === 15) {
        const item = take(1)[0];
        return Array.from({ length: take(4).readInt32BE() }, () => read(item, input));
    }
    if (type !== 12) throw new Error(`unexpected Thrift type ${type}`);
    const out = {};
    for (;;) {
        const field = take(1)[0];
        if (field === 0) return out;
        const id = take(2).readInt16BE();
        out[id] = read(field, input);
    }
};

/** Asks until `probe` gives a value, for at most `timeout` ms. */
export const until = async (what, probe, timeout = 5_000) => {
    const deadline = Date.now() + timeout;
    for (;;) {
        const value = probe();
        if (value) return value;
        if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
        await Bun.sleep(20);
    }
};

export class Simulator {
    /** What the gateways answer to a frame, in their TX_ACK. */
    answer = "NONE";
    /** Frames that the gateways were given and no test has taken yet. */
    frames = [];
    /** Frames a device ignores: their counter is not above the last one. */
    ignored = [];
    sockets = {};
    /** Gateways whose PULL_DATA the server has acknowledged. */
    reached = new Set();
    token = 0;
    boots = 0;

    /**
     * `devices` maps the name of each device to its class, or to
     * `{ class, periodicity }`: a Class B device has a ping slot about every
     * 2^periodicity seconds (0, the default, up to 7).
     */
    static async start(devices) {
        const simulator = new Simulator();
        simulator.directory = mkdtempSync(join(tmpdir(), "tagline-lns-"));
        try {
            chmodSync(simulator.directory, 0o700);
            simulator.seed(devices);
            await simulator.boot();
        } catch (error) {
            await simulator.stop().catch(() => {});
            throw error;
        }
        return simulator;
    }

    seed(devices) {
        const path = join(this.directory, "lns.sqlite3");
        const init = Bun.spawnSync([BIN, "lns", "init", "--db", path, "--operator-key-file", join(this.directory, "operator.key")]);
        if (init.exitCode !== 0) throw new Error(`lns init failed:\n${init.stderr}`);
        this.db = new Database(path);
        this.db.exec("PRAGMA busy_timeout=3000; PRAGMA foreign_keys=ON");
        this.db.exec("INSERT INTO tenants(tenant_id,name) VALUES('sim','sim')");
        this.db.exec("INSERT INTO network_policies(id,tenant_id,name,net_id) VALUES('policy','sim','policy','000013')");
        this.db.exec("INSERT INTO applications(id,tenant_id,name) VALUES('app','sim','app')");
        this.db.exec("INSERT INTO device_groups(id,tenant_id,network_policy_id,name) VALUES('group','sim','policy','group')");
        for (const gateway of [NEAR, FAR, UNREACHABLE]) {
            this.db.prepare("INSERT INTO gateways(gateway_eui,tenant_id,name,class_b_downlink,beacon_enabled) VALUES(?1,'sim',?1,1,1)").run(gateway);
        }
        this.devices = {};
        Object.entries(devices).forEach(([name, options], index) => {
            const id = index + 1;
            const { class: deviceClass, periodicity = 0 } = typeof options === "string" ? { class: options } : options;
            const device = { eui: `00000000000000a${id}`, address: 0x26010000 + id, counter: 0, heard: 0, class: deviceClass };
            this.devices[name] = device;
            this.db
                .prepare("INSERT INTO device_profiles(id,tenant_id,group_id,application_id,name,device_class,published_at,ping_slot_periodicity) VALUES(?1,'sim','group','app',?1,?2,CURRENT_TIMESTAMP,?3)")
                .run(name, deviceClass, deviceClass === "B" ? periodicity : null);
            this.db
                .prepare("INSERT INTO devices(dev_eui,tenant_id,join_eui,device_profile_id,name,join_credential_ref) VALUES(?1,'sim','0000000000000001',?2,?2,'sim')")
                .run(device.eui, name);
            this.db
                .prepare("INSERT INTO device_sessions(tenant_id,activation_id,dev_eui,dev_addr,network_session_key,application_session_key) VALUES('sim',?,?,?,?,?)")
                .run(id, device.eui, device.address, NETWORK_KEY, APPLICATION_KEY);
            this.db
                .prepare("INSERT INTO device_activations(tenant_id,activation_id,dev_eui,dev_addr) VALUES('sim',?,?,?)")
                .run(id, device.eui, device.address);
        });
    }

    async boot() {
        const probe = await Bun.udpSocket({ hostname: "127.0.0.1" });
        const port = probe.port;
        probe.close();
        this.boots += 1;
        this.reached.clear();
        const log = openSync(join(this.directory, `output-${this.boots}.log`), "w");
        this.process = Bun.spawn(
            [BIN, "lns", "serve", "--dev", "--db", "lns.sqlite3", "--join=in-process", "--join-db", "join.sqlite3", "--rpc-unix", "rpc.sock", "--udp-listen", `127.0.0.1:${port}`],
            { cwd: this.directory, stdout: log, stderr: log },
        );
        await until("the server to listen", () => {
            if (this.process.exitCode !== null) throw new Error(`the server ended:\n${this.log().slice(-2000)}`);
            return /"scope":"lns.udp","event":"listener_started"/.test(this.log());
        }, 15_000);
        for (const gateway of [NEAR, FAR, UNREACHABLE]) {
            this.sockets[gateway] = await Bun.udpSocket({
                connect: { hostname: "127.0.0.1", port },
                socket: { data: (_, packet) => this.receive(gateway, packet) },
            });
        }
        const pull = () => {
            this.send(NEAR, PULL_DATA);
            this.send(FAR, PULL_DATA);
            if (this.reconnected) this.send(UNREACHABLE, PULL_DATA);
        };
        this.pull = pull;
        pull();
        await until("the server to answer its gateways", () => this.reached.size >= 2);
        this.pulls = setInterval(pull, 5_000);
    }

    send(gateway, kind, body, token = (this.token = (this.token + 1) & 0xffff)) {
        const head = Buffer.from([2, token >> 8, token & 255, kind]);
        const packet = [head, Buffer.from(gateway, "hex")];
        if (body) packet.push(Buffer.from(JSON.stringify(body)));
        this.sockets[gateway].send(Buffer.concat(packet));
    }

    receive(gateway, packet) {
        if (packet[3] === PULL_ACK) this.reached.add(gateway);
        if (packet[3] !== PULL_RESP) return;
        const { txpk } = JSON.parse(packet.subarray(4).toString());
        const frame = decode(Buffer.from(txpk.data, "base64"));
        const device = Object.values(this.devices).find(({ address }) => address === frame.address);
        if (frame.counter > device.heard) device.heard = frame.counter;
        else this.ignored.push({ device: device.eui, last: device.heard, counter: frame.counter, text: frame.text });
        // What the server had stored when it sent the frame.
        this.frames.push({ gateway, txpk, ...frame, stored: this.attempt(device)?.status });
        this.send(gateway, TX_ACK, { txpk_ack: { error: this.answer } }, packet.readUInt16BE(1));
    }

    /** The bytes of the next uplink of a device. `options` are its MAC commands, in hex. */
    uplink(name, { confirmed = false, classB = false, options = "" } = {}) {
        const device = this.devices[name];
        const counter = (device.counter += 1);
        const commands = Buffer.from(options, "hex");
        const head = Buffer.alloc(8);
        head[0] = confirmed ? 0x80 : 0x40;
        head.writeUInt32LE(device.address, 1);
        head[5] = (classB ? 0x10 : 0) | commands.length;
        head.writeUInt16LE(counter, 6);
        const message = Buffer.concat([head, commands, Buffer.from([7]), crypt(UPLINK, device.address, counter, Buffer.from("up"))]);
        return Buffer.concat([message, mic(UPLINK, device.address, counter, message)]);
    }

    /** A gateway heard `phy` when its clock showed `tmst`. */
    hear(gateway, tmst, phy, rssi = -40) {
        const packet = { tmst, freq: 868.1, chan: 0, rfch: 0, stat: 1, modu: "LORA", datr: "SF7BW125", codr: "4/5", rssi, lsnr: 5, size: phy.length, data: phy.toString("base64") };
        this.send(gateway, PUSH_DATA, { rxpk: [packet] });
    }

    queue(name, text) {
        const now = Date.now();
        this.db
            .prepare("INSERT INTO downlink_queue(tenant_id,dev_eui,correlation_id,fport,payload,priority,status,created_at_ms,expires_at_ms) VALUES('sim',?,?,7,?,'normal','queued',?,?)")
            .run(this.devices[name].eui, crypto.randomUUID(), Buffer.from(text), now, now + 300_000);
    }

    /** The key of `lns init`, which may act for every tenant. */
    operatorKey() {
        return readFileSync(join(this.directory, "operator.key"), "utf8").trim();
    }

    /**
     * Calls the API for a tenant. `fields` are the arguments after the context,
     * by their number in the IDL. Gives the result, or throws an error whose
     * `exception` is `{ id: fields }` of the one that the method declares.
     */
    async call(method, fields, { key = this.operatorKey(), tenant = "sim", idempotencyKey } = {}) {
        const context = { 1: thrift.string(key) };
        if (idempotencyKey) context[3] = thrift.string(idempotencyKey);
        if (tenant) context[4] = thrift.string(tenant);
        const call = Buffer.concat([int32(0x80010001 | 0), thrift.string(method).bytes, int32(1), struct({ 1: struct(context), ...fields }).bytes]);
        const socket = connect(join(this.directory, "rpc.sock"));
        try {
            socket.write(Buffer.concat([int32(call.length), call]));
            let reply = Buffer.alloc(0);
            for await (const chunk of socket) {
                reply = Buffer.concat([reply, chunk]);
                if (reply.length >= 4 && reply.length >= 4 + reply.readInt32BE(0)) break;
            }
            if (reply[7] !== 2) throw new Error(`${method} failed: ${reply.toString("latin1")}`);
            const result = read(12, { bytes: reply, at: 4 + 4 + 4 + reply.readInt32BE(8) + 4 });
            const declared = Object.keys(result).find((id) => id !== "0");
            if (declared) throw Object.assign(new Error(`${method} answered with exception ${declared}`), { exception: result });
            return result[0];
        } finally {
            socket.destroy();
        }
    }

    /** Queues a downlink as an application does, through the API. */
    async enqueue(name, payload) {
        const downlink = struct({
            1: thrift.string(this.devices[name].eui),
            2: thrift.string(crypto.randomUUID()),
            3: thrift.i32(7),
            4: thrift.bool(false),
            5: thrift.string(payload),
            6: thrift.i32(1),
        });
        await this.call("DownlinkService:enqueueDownlink", { 2: downlink });
    }

    /** From now on the third gateway can be reached too. */
    reconnect() {
        this.reconnected = true;
        this.pull();
    }

    attempt(device) {
        return this.db
            .query("SELECT q.status AS queue, a.status, a.tx_ack_code AS code, a.gateway_eui AS gateway FROM downlink_queue q LEFT JOIN downlink_attempts a ON a.downlink_id=q.id WHERE q.dev_eui=? ORDER BY q.id DESC, a.id DESC LIMIT 1")
            .get(device.eui);
    }

    /** The next frame for a device. */
    frame(name, timeout) {
        const { address } = this.devices[name];
        return until(`a frame for ${name}`, () => {
            const index = this.frames.findIndex((frame) => frame.address === address);
            return index < 0 ? null : this.frames.splice(index, 1)[0];
        }, timeout);
    }

    /** How the last downlink of a device ended. */
    outcome(name) {
        return until(`the downlink of ${name} to end`, () => {
            const attempt = this.attempt(this.devices[name]);
            return attempt && ["acknowledged", "failed"].includes(attempt.queue) ? attempt : null;
        });
    }

    log() {
        return readFileSync(join(this.directory, `output-${this.boots}.log`), "utf8");
    }

    /** Stops the server but keeps its data; `boot` starts it again. */
    async halt() {
        clearInterval(this.pulls);
        let code = null;
        if (this.process) {
            this.process.kill("SIGTERM");
            const kill = setTimeout(() => this.process.kill("SIGKILL"), 10_000);
            code = await this.process.exited;
            clearTimeout(kill);
        }
        const leaks = this.process ? this.log().split("\n").filter((line) => /leak|panic/i.test(line)) : [];
        for (const socket of Object.values(this.sockets)) socket.close();
        this.sockets = {};
        this.process = null;
        return { code, leaks };
    }

    /** Stops the server; gives its exit code and what it logged about leaks. */
    async stop() {
        const stopped = await this.halt();
        this.db?.close();
        if (!process.env.LNS_KEEP) rmSync(this.directory, { recursive: true, force: true });
        return stopped;
    }
}
