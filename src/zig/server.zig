// Saltare network core (v0.11).
//
// Single-threaded non-blocking event loop on top of epoll, with HTTP/1.1
// keep-alive, a shared pool for read buffers, and per-connection idle
// timeouts driven by a hashed timer wheel. RSS scales with the number of
// *in-flight* requests rather than the number of *open keep-alive
// connections*; slow / stuck clients cannot pin Connection structs in
// memory because the timer wheel reaps them.
//
// Out of scope (planned for later):
//   - write-buffer size cap / streaming response bodies (v0.12+)
//   - multi-worker (v1.0)
//   - kqueue backend for macOS — see eventloop.zig's compileError

const std = @import("std");
const builtin = @import("builtin");
const http = @import("http.zig");
const bridge = @import("bridge.zig");
const eventloop = @import("eventloop.zig");
const pool_mod = @import("pool.zig");
const tls = @import("tls.zig");
const ws = @import("ws.zig");
const timer = @import("timer.zig");
const h2 = @import("h2.zig");
const h2_encoder = @import("h2_encoder.zig");
const h2_response = @import("h2_response.zig");
// v1.12 (macOS): Darwin-only process stats, reached exclusively from inside
// `comptime builtin.os.tag == .macos` branches. The import itself is free on
// Linux — Zig analyzes container decls lazily, so this module's
// mach/libproc cimport is never touched there, which is what keeps those
// headers out of the Linux build.
const procstats_darwin = @import("procstats_darwin.zig");

const c = @import("server_c");

// sendfile(2), declared per platform. The signatures are incompatible:
//
//   Linux:   sendfile(out_fd, in_fd, off_t *offset, size_t count)
//   Darwin:  sendfile(int fd, int s, off_t offset, off_t *len,
//                     struct sf_hdtr *hdtr, int flags)
//
// (an earlier revision documented FreeBSD's 7-arg shape here — Darwin
// takes 6 args, with the byte count in/out via `len` and a 0/-1 return.)
//
// and the offset handling differs too, which is the part that actually
// matters. Linux takes a *pointer* and advances it for you. Darwin takes
// the offset **by value** and only honours it on the first call of a
// stream; afterwards the kernel continues from where it left off, so the
// caller has to keep its own cursor. sendFileChunk normalises both into
// "give me the next chunk from this offset" so the caller's loop is
// identical on either platform.
extern fn sendfile(out_fd: c_int, in_fd: c_int, offset: *c.off_t, count: usize) isize;

/// Darwin's `struct sf_hdtr` is the scatter/gather descriptor; NULL means
/// "no header/trailer", which is all we need. Declared as opaque so
/// sys/sendfile.h stays out of the cimport.
const SfHdtr = opaque {};

/// Darwin's `sendfile`, under its real name.
///
/// v1.12: this used to be declared as `extern fn sendfile_darwin`, renamed
/// so the two platforms' incompatible signatures could share a file. But
/// for an `extern fn` the Zig identifier *is* the symbol — renaming the
/// declaration renames the call, it does not alias anything. So the macOS
/// wheel compiled, passed delocate's platform check, and then failed to
/// load: "symbol not found in flat namespace '_sendfile_darwin'", a name
/// no system provides. `_sendfile` is present in libSystem; `_sendfile_darwin`
/// never was.
///
/// The signatures cannot share one scope, so Darwin's lives in a struct that
/// is only ever formed on Darwin (the `if` is comptime, and the type is
/// resolved per branch). That lets both spell the symbol `sendfile`.
const darwin = if (builtin.os.tag == .macos) struct {
    extern "c" fn sendfile(
        fd: c_int,
        s: c_int,
        offset: c.off_t,
        len: ?*c.off_t,
        hdtr: ?*SfHdtr,
        flags: c_int,
    ) c_int;
} else struct {};

/// Copy up to `len` bytes from `file_fd` at `offset` to `sock_fd`.
/// Returns the byte count, or a negative errno (as the raw syscalls do).
inline fn sendFileChunk(sock_fd: c_int, file_fd: c_int, offset: c.off_t, len: usize) isize {
    if (comptime builtin.os.tag == .linux) {
        // Linux advances `off` itself, but the caller keeps its own
        // cursor, so hand it a scratch copy and let the caller do the
        // arithmetic. That keeps one loop for both platforms.
        var off = offset;
        return sendfile(sock_fd, file_fd, &off, len);
    }
    // Darwin returns 0 on success (bytes via *len) or -1 with errno —
    // unlike Linux, which returns the byte count or -errno. Normalise
    // to the Linux convention so the caller's loop stays identical.
    var n: c.off_t = @intCast(len);
    if (darwin.sendfile(file_fd, sock_fd, offset, &n, null, 0) != 0) {
        return -@as(isize, @intCast(std.c._errno().*));
    }
    return @intCast(n);
}

// accept4 is a Linux/glibc extension. Defining _GNU_SOURCE in the @cImport
// would expose it but also pulls in glibc's `__CONST_SOCKADDR_ARG`
// transparent-union magic, which breaks `bind()` translation. Declaring
// the prototype ourselves keeps the rest of the cimport clean.
//
// v1.12 (macOS): Darwin has no accept4. The declaration is unreferenced
// on Darwin — `acceptOne` compiles the accept4 call only on Linux, and an
// `extern fn` that is never called emits no relocation — so it is safe to
// leave in place. Darwin falls back to plain accept(2) plus the two
// fcntl(2) calls accept4 would have folded in: two syscalls per accepted
// connection instead of one, and a brief window in blocking mode between
// accept and fcntl. Neither matters here, because the accept loop is
// single-threaded and the descriptors are marked CLOEXEC before anything
// can fork or exec.
extern fn accept4(
    sockfd: c_int,
    addr: ?*anyopaque,
    addrlen: ?*c_uint,
    flags: c_int,
) c_int;

/// Set O_NONBLOCK and FD_CLOEXEC on `fd`. Returns false if either fcntl
/// fails, in which case the caller must close the descriptor.
fn setNonBlockCloexec(fd: c_int) bool {
    // fcntl is variadic; a bare `0` literal is comptime_float-ish to Zig and
    // has to be cast to the concrete argument type.
    const flags = c.fcntl(fd, c.F_GETFL, @as(c_int, 0));
    if (flags < 0 or c.fcntl(fd, c.F_SETFL, flags | c.O_NONBLOCK) < 0) return false;
    const fd_flags = c.fcntl(fd, c.F_GETFD, @as(c_int, 0));
    if (fd_flags < 0 or c.fcntl(fd, c.F_SETFD, fd_flags | c.FD_CLOEXEC) < 0) return false;
    return true;
}

/// socket(2), non-blocking and close-on-exec.
///
/// v1.12 (macOS): SOCK_NONBLOCK and SOCK_CLOEXEC are Linux extensions to
/// socket(2) and Darwin does not define either, so passing them there is
/// a compile error, not a runtime one. Darwin gets the same end state via
/// the two fcntl(2) calls those flags would have saved. Everywhere in this
/// file that needs a non-blocking, non-inheriting descriptor goes through
/// here rather than calling c.socket directly.
fn socketNonBlock(domain: c_int, sock_type: c_int, protocol: c_int) c_int {
    if (comptime builtin.os.tag == .linux) {
        return c.socket(domain, sock_type | c.SOCK_NONBLOCK | c.SOCK_CLOEXEC, protocol);
    }
    const fd = c.socket(domain, sock_type, protocol);
    if (fd < 0) return fd;
    if (!setNonBlockCloexec(fd)) {
        _ = c.close(fd);
        return -1;
    }
    return fd;
}

/// Accept one connection, non-blocking and close-on-exec.
inline fn acceptOne(
    listen_fd: c_int,
    addr: *anyopaque,
    addr_len: *c_uint,
) c_int {
    if (comptime builtin.os.tag == .linux) {
        return accept4(listen_fd, addr, addr_len, c.SOCK_NONBLOCK | c.SOCK_CLOEXEC);
    }
    // Darwin declares accept(2) with a concrete `struct sockaddr *`
    // rather than the `void *` accept4 takes, so cast to whatever the
    // local cimport produced. The caller always passes a
    // `struct sockaddr_storage`, which is the documented requirement
    // for accept(2) anyway.
    const fd = c.accept(listen_fd, @ptrCast(@alignCast(addr)), addr_len);
    if (fd < 0) return fd;
    // Best-effort in the same spirit as the setsockopt calls below: a
    // failure here would leak the descriptor, so close it and report
    // failure rather than hand back a socket that is blocking or
    // inheritable across exec.
    if (!setNonBlockCloexec(fd)) {
        _ = c.close(fd);
        return -1;
    }
    return fd;
}

// glibc-only. `extern fn` would fail to resolve at .so load time on
// musl (musllinux wheel target), so we look up the symbol via
// `dlsym(RTLD_DEFAULT, ...)` lazily; missing → no-op.
const dl = @import("dlfcn");
const MallocTrim = *const fn (usize) callconv(.c) c_int;
var g_malloc_trim_server: ?MallocTrim = null;
var g_malloc_trim_probed: bool = false;
fn malloc_trim(pad: usize) c_int {
    if (!g_malloc_trim_probed) {
        g_malloc_trim_probed = true;
        const sym = dl.dlsym(null, "malloc_trim");
        if (sym != null) g_malloc_trim_server = @ptrCast(@alignCast(sym));
    }
    if (g_malloc_trim_server) |fp| return fp(pad);
    return 0; // musl path: no-op, succeed silently
}

/// Single source of truth for the version string across the Zig core.
/// `module.zig`'s `version()` returns this, and it backs the default
/// `Server:` header below — keeping both from drifting the way the old
/// hardcoded "1.6.0" / "1.9.0" literals did.
pub const VERSION = "1.14.0";
const SERVER_HEADER = "saltare/" ++ VERSION;

/// Per-connection deadlines, in seconds. Set by `run()` for the duration of
/// one `serve()` call. Defaults match what the Python `saltare.run()`
/// wrapper passes when the user provides nothing.
pub const Timeouts = struct {
    /// From accept (or TLS handshake start) to "headers fully parsed".
    /// Bounds the slowloris window.
    header_secs: u32 = 5,
    /// Between requests on a keep-alive connection. After this many seconds
    /// of inactivity following a response, the connection is closed.
    keep_alive_secs: u32 = 5,
    /// From "headers parsed" to "body fully received". Bounds slow-body
    /// attacks (drip-feeding chunked or Content-Length bodies).
    body_secs: u32 = 30,
    /// Maximum time spent in the .writing state. A client that won't drain
    /// the response (won't read its socket) cannot pin a write buffer
    /// indefinitely.
    write_secs: u32 = 30,
    /// Maximum seconds the I/O loop will keep running after SIGTERM/SIGINT
    /// before forcing exit. Used for k8s/systemd rolling deploys: in-flight
    /// requests get to finish; after this many seconds, the process exits
    /// regardless. Idle keep-alive connections drain via `keep_alive_secs`.
    shutdown_secs: u32 = 30,
    /// Server-side WebSocket keepalive interval. Every this many seconds
    /// saltare sends an empty `ping` frame to each open WS connection. If
    /// no inbound frame (including the resulting `pong`) is observed in
    /// `2 * ws_keepalive_secs`, the connection is torn down. Bounds the
    /// RAM cost of long-lived WS sockets that have silently disconnected
    /// (e.g. NAT timeouts, mobile network drops).
    ws_keepalive_secs: u32 = 20,
};

/// Optional observability hooks. Each off by default so the v0.15 release
/// doesn't change the RAM floor for users who don't ask for it.
pub const Observability = struct {
    /// If non-null, requests whose path equals this string are intercepted
    /// in Zig and answered with a Prometheus-format text dump of saltare's
    /// counters. The user app never sees the request. A common choice:
    /// "/metrics".
    metrics_path: ?[]const u8 = null,
    /// If non-null, requests whose path equals this string get a fixed
    /// 200 OK + body "ok\n" answered entirely from Zig — no Python
    /// dispatch, no FastAPI overhead. v1.3 addition for k8s liveness /
    /// readiness probes that hit hard, often (every few seconds), and
    /// don't need the full ASGI stack to serve. A common choice: "/healthz".
    health_path: ?[]const u8 = null,
    /// If true, every completed request emits a one-line JSON record to
    /// stderr (method, path, status, bytes_sent, latency_us, user_agent).
    /// Off by default — when off, zero work happens per request.
    access_log: bool = false,
    /// If non-null, JSON access-log lines go to this file path instead
    /// of stderr. The file is opened with `O_WRONLY | O_APPEND |
    /// O_CREAT | O_CLOEXEC` and the fd is closed at server shutdown.
    /// External log rotation (logrotate's `copytruncate`, or
    /// `mv + reload`) won't be picked up — saltare doesn't reopen mid-
    /// run. Best-effort: any open() failure logs once to stderr and
    /// falls back to stderr writes.
    access_log_path: ?[]const u8 = null,
    /// v1.6 access-log path-filter list. Each entry is matched exactly
    /// against `req.target()` (request-line target, including query string
    /// if present); a hit skips the log line for that request. Useful
    /// for muting noisy probes (`/metrics`, `/healthz`, `/favicon.ico`,
    /// `/admin/drain`, `/debug/dispatch`) without losing app-traffic
    /// visibility. Empty slice = no filtering (every request logged).
    /// The CSV is split at run() time and stored as a slice of slices;
    /// per-request cost is one linear scan, bounded by the entry count
    /// (typically <10).
    access_log_exclude: []const []const u8 = &.{},
    /// v1.7 — when true, emit a single stderr line every time a WS
    /// upgrade is rejected (the app emitted `websocket.close` before
    /// `websocket.accept`, or its `connect` coroutine raised). Line
    /// shape: `saltare: ws-reject path=<url> code=<int> reason=<...>`.
    /// Operational diagnostic for Channels' Origin/Host/Auth middleware
    /// rejecting connects — without it operators couldn't see *why*.
    /// Off by default (zero overhead when off).
    ws_reject_log: bool = false,
    /// v1.7.1 — interval between forced asyncio pumps for live WS
    /// connections, in milliseconds. Default 50 ms (`channel_layer.group_send`
    /// latency feels instantaneous to most operators). Lower it for
    /// trading-floor / chat-room workloads that need <50 ms server
    /// push latency; raise it (e.g. 200 ms) on bandwidth-pinched
    /// deployments where the pump cost matters more than tail
    /// latency. Bounded by `WS_PUMP_MIN_INTERVAL_MS` (10 ms) on the
    /// low end to keep the spin under control.
    ws_pump_interval_ms: u32 = 50,
    /// If true, the dispatcher honours `X-Forwarded-For` /
    /// `X-Forwarded-Proto` from the request to populate `scope["client"]`
    /// and `scope["scheme"]`. Only enable behind a trusted reverse proxy
    /// that strips client-supplied X-Forwarded-* headers — otherwise
    /// clients can spoof their address.
    proxy_headers: bool = false,
    /// If true, OPTIONS requests bearing an `Origin` header are answered
    /// from Zig with permissive CORS headers (`Access-Control-Allow-
    /// Origin: *`, common methods + headers). Skips Python dispatch for
    /// preflight requests, which is useful for browser-heavy SPAs that
    /// fire one preflight per cross-origin route. Off by default; only
    /// enable if your app's CORS policy actually IS permissive — Zig
    /// doesn't read your app's allow-list.
    cors_preflight_allow_all: bool = false,
    /// If true, the first line of every accepted connection is parsed
    /// as a HAProxy PROXY-protocol v1 header (`PROXY TCP4 src dst sport
    /// dport\r\n`) OR a v2 binary header (`\r\n\r\n\0\r\nQUIT\n` +
    /// 12-byte signature + variable payload). Auto-detects via the
    /// first 12 bytes. The src address replaces the TCP peer for rate
    /// limiting + access logging — required when saltare sits behind a
    /// L4 load balancer (AWS NLB / ALB, HAProxy, GCP TCP LB) that
    /// won't add HTTP headers like `X-Forwarded-For`. Connections
    /// that don't start with a valid header get closed immediately.
    proxy_protocol: bool = false,
    /// Optional override for the `Server:` response header. `null`
    /// keeps the saltare default (`saltare/<version>`); empty string
    /// omits the header entirely (useful for white-label deployments
    /// or to hide the server identity). The override is built once
    /// at server start and stored in `g_server_line`; per-response
    /// cost is a single `{s}` substitution.
    server_header: ?[]const u8 = null,
    /// If true, saltare issues an internal `GET /` to the user app
    /// after `lifespan.startup` completes — warms FastAPI route
    /// compilation, pydantic validators, etc. — so the first real
    /// client request doesn't pay the cold-start cost. Skipped if
    /// the app responds non-2xx (we don't want a buggy startup to
    /// look like a successful warm).
    startup_request: bool = false,
    /// If non-null, requests to this path return a top-N tracemalloc
    /// dump (Python heap allocations grouped by source line). Setting
    /// this also auto-enables `tracemalloc.start()` at startup so the
    /// snapshots are populated. Diagnostic only — leak hunts in
    /// long-running deployments. The user app never sees the request.
    tracemalloc_path: ?[]const u8 = null,
    /// If true, GET / HEAD requests for `/favicon.ico` are answered
    /// from Zig with `204 No Content`. Browsers spam this path on
    /// every page load; without this flag every hit serialises through
    /// FastAPI's routing for a 404. Costs zero RAM when off.
    favicon_204: bool = false,
    /// v1.4 Prometheus latency histogram. When true, `/metrics` emits
    /// `saltare_request_duration_seconds_bucket` with fixed buckets
    /// (1ms..60s) plus `_sum` / `_count`. Buckets cost 16 × u64
    /// counters = 128 B per worker; off by default since most ops
    /// only need the existing counter set.
    latency_histogram: bool = false,
    /// v1.5 dispatch introspection endpoint. When set (e.g.
    /// `/debug/dispatch`) saltare answers with a JSON snapshot of
    /// in-flight dispatch state: open connections, in-flight requests,
    /// stalled list, draining flag, RSS, rate-limit table size. Same
    /// info as the SIGUSR1 dump but reachable from a probe / curl;
    /// useful in containers where signals are awkward.
    dispatch_path: ?[]const u8 = null,
    /// v1.5 dispatch endpoint shared-secret. When non-null, the
    /// `/debug/dispatch` endpoint requires `Authorization: Bearer
    /// <token>` and 401s otherwise. Cheap defense-in-depth for
    /// network namespaces where the operator can't fully gate the
    /// route via a sidecar / istio policy.
    dispatch_token: ?[]const u8 = null,
    /// v1.5 hot-reload runtime config. When set, on `SIGHUP` saltare
    /// re-reads this file and atomically swaps a small subset of
    /// `Limits` / `Observability` fields without a process restart.
    /// Format is `key=value` lines (one per line, `#` for comments):
    ///
    ///     rate_limit_per_sec=100
    ///     rate_limit_burst=200
    ///     max_connections_per_ip=50
    ///     access_log=true
    ///
    /// Unknown keys / parse errors log a warning and keep the previous
    /// value. The connection-handler hot path reads these via plain
    /// loads on `g_limits` / `g_obs`, so the swap is observed on the
    /// next request without locking.
    runtime_config_path: ?[]const u8 = null,
    /// v1.6 graceful-drain endpoint. POST/PUT to this path flips the
    /// worker into the same drain mode SIGTERM triggers: stop accepting,
    /// let in-flight finish, exit cleanly. Pair with `health_path` so
    /// k8s readiness probes start failing as soon as the drain begins;
    /// the kubelet stops routing traffic before the existing connections
    /// time out. Defense-in-depth: GET on the same path returns the
    /// current draining state without flipping it (idempotent probe
    /// for monitoring). Off by default. No Python dispatch.
    drain_path: ?[]const u8 = null,
    /// v1.14: comma-separated IPs/CIDRs allowed to supply X-Forwarded-*
    /// when `proxy_headers` is on. `null` / empty keeps the loopback
    /// default; `"*"` trusts every peer. Used by the Zig rate limiter so
    /// a spoofed header cannot dodge a per-IP bucket.
    forwarded_allow_ips: ?[]const u8 = null,
};

/// Resource ceilings that turn the architectural RAM win into a guaranteed
/// upper bound under adversarial load. Set by `run()`; checked at accept
/// time, parse time, and keep-alive reset.
pub const Limits = struct {
    /// Maximum declared body size for a single HTTP request, in bytes.
    /// 0 (the default since v1.14) means unlimited, matching uvicorn and
    /// daphne; RAM stays bounded by the streaming buffer, not by the
    /// declared length. A non-zero value makes a `Content-Length` (or
    /// end-of-chunked-decode) larger than it a 413.
    max_request_body: usize = 0,
    /// Maximum number of accepted connections held open at once. Beyond
    /// this we accept the kernel's connection (we have to, to drain the
    /// listen backlog) and immediately close it; client sees a TCP RST.
    max_concurrent_connections: u32 = 1024,
    /// Maximum number of HTTP requests served on a single keep-alive
    /// connection before saltare forces `Connection: close`. Recycles
    /// CPython's pymalloc arenas by amortising any per-request fragmentation
    /// across many shorter-lived TCP connections.
    max_keepalive_requests: u32 = 1000,
    /// Per-IP request rate ceiling (requests / second). Zero disables.
    /// When set, each request's source IP is tracked in a bounded
    /// hash table; bursts beyond `rate_limit_burst` consecutive requests
    /// in less than `1/rate_limit_per_sec` seconds get a 429 response
    /// from Zig before the user app sees them. Token bucket: refilled at
    /// `rate_limit_per_sec` tokens / second up to `rate_limit_burst`.
    rate_limit_per_sec: u32 = 0,
    rate_limit_burst: u32 = 100,
    /// Per-IP open-connection ceiling. Zero disables. When set, a peer
    /// that already holds this many connections gets a TCP-level close
    /// at accept time (no HTTP response — the kernel sends a RST). The
    /// per-IP table is shared with the rate limiter; both share the
    /// 4096-entry cap.
    max_connections_per_ip: u32 = 0,
    /// `listen(2)` backlog. Default 256 covers most setups; bursty
    /// public-facing servers behind no L4 LB may want 1024+ to absorb
    /// SYN bursts without dropping. Capped by `net.core.somaxconn` —
    /// the kernel silently truncates if you ask for more.
    listen_backlog: c_int = 256,
    /// TCP keepalive cadence (seconds). All zero-or-negative values
    /// fall back to the kernel default (usually 7200/75/9 — way too
    /// long for mobile clients). Setting them tightens dead-conn
    /// detection: idle conns send the first probe after `tcp_keepidle`
    /// seconds, then a probe every `tcp_keepintvl`, and give up after
    /// `tcp_keepcnt` unanswered probes. `SO_KEEPALIVE` is set
    /// unconditionally on every accepted socket.
    tcp_keepidle: i32 = 0,
    tcp_keepintvl: i32 = 0,
    tcp_keepcnt: i32 = 0,
    /// `TCP_USER_TIMEOUT` (Linux). Maximum milliseconds an in-flight
    /// write can stay un-acked before the kernel tears the connection
    /// down. More aggressive than keepalive: keepalive only fires on
    /// idle conns, USER_TIMEOUT also caps stuck writes. Zero =
    /// kernel default (effectively infinite). Recommended on flaky
    /// network paths (mobile, satellite).
    tcp_user_timeout_ms: i32 = 0,
    /// If true, raise the soft `RLIMIT_NOFILE` to the hard limit at
    /// startup so saltare can saturate `max_concurrent_connections`
    /// without fighting the user's default-1024 fd cap. No-op on macOS.
    auto_raise_nofile: bool = false,
    /// Hard ceiling on a single connection's wall-clock lifetime, in
    /// seconds. Zero disables. When set, a connection past this age
    /// is closed at the start of its next request — protects against
    /// long-lived connections accumulating per-conn state in the
    /// app or pinning Python heap fragments. Stricter than
    /// `max_keepalive_requests`, which is request-count based.
    max_connection_lifetime_secs: u32 = 0,
    /// `TCP_FASTOPEN` server-side queue length. Zero disables. When
    /// set, the kernel issues TFO cookies; subsequent connections
    /// from the same client carry payload in the SYN, saving 1 RTT.
    /// Linux ≥ 3.7. Recommended value: same as `listen_backlog` (256).
    /// Wins are visible only when clients themselves opt into TFO.
    tcp_fastopen_qlen: c_int = 0,
    /// Maximum length of the request-target (path + query). Zero = no
    /// explicit cap (still implicitly bounded by the read-buffer). Any
    /// request whose request-line target exceeds this gets a 414 URI
    /// Too Long. Defends apps that do unbounded path-based dispatch
    /// against pathological clients sending multi-KiB URIs.
    max_request_uri: u32 = 8192,
    /// Maximum bytes of the entire request head section (request-line
    /// + all headers + CRLFs, up to and including the terminating
    /// blank line). Zero = no explicit cap. Larger heads are rejected
    /// with 431 before allocating the large pool buffer. Tighter than
    /// the implicit pool-buffer ceiling (~64 KiB). RFC 7230 §3.2.5.
    max_request_head_bytes: u32 = 0,
    /// v1.14: max WebSocket message size (uvicorn's `--ws-max-size`,
    /// default 16 MiB). Applies to fragmented inbound reassembly and the
    /// Python outbound cap.
    ws_max_size: usize = 16 * 1024 * 1024,
    /// v1.14: recycle a worker after this many requests (0 = never).
    max_requests_per_worker: u64 = 0,
    /// v1.14: respawn a crashed worker instead of tearing the cluster down.
    respawn_workers: bool = false,
    /// v1.14: send `READY=1` to systemd once the listener is accepting.
    sd_notify: bool = false,
    /// v1.14: re-arm body/write timeouts on activity rather than from the
    /// start of the phase. Enabled by default; false restores the v1.13
    /// total-duration semantics.
    inactivity_timeouts: bool = true,
    /// v1.14: accept an HTTP/2 connection preface without the h2c upgrade.
    h2_prior_knowledge: bool = false,
    /// v1.15: set SO_REUSEPORT so a reload generation can bind the same
    /// address before the old one drains (zero-downtime dev reload).
    reuse_port: bool = false,
};

// ---------------------------------------------------------------------------
// Per-IP token-bucket rate limiter (v1.3). Single-threaded, bounded size.
// Each entry is (peer [16]u8, tokens f32, last_refill_ns i64) → ~32 B per
// tracked IP. Cap at 4096 entries; once full we evict the oldest. Lookups
// + inserts are O(N) linear scan over the array — fast at this size, no
// hash table allocation noise. The IO loop is single-threaded, so no
// locking. Active only when `g_limits.rate_limit_per_sec > 0`.
const RateLimitEntry = struct {
    peer: [16]u8,
    tokens: f32,
    last_refill_ns: i64,
    /// Number of currently-open connections from this peer. Maintained
    /// by `acceptAll` (++) and `Connection.destroy` (--). Used by the
    /// `max_connections_per_ip` cap; safe to ignore when the cap is 0.
    open_conns: u32,
};

const RATE_LIMIT_MAX_IPS: usize = 4096;
var g_rl_entries: [RATE_LIMIT_MAX_IPS]RateLimitEntry = undefined;
var g_rl_count: usize = 0;

fn rateLimitReset() void {
    g_rl_count = 0;
}

/// Encode an IPv4 or IPv6 peer address into a uniform 16-byte key. v4
/// maps to the v4-in-v6 form (top 80 bits zero, then 0xFFFF, then the
/// v4 32 bits) so a v4 client and a v6 client with the same numeric ID
/// don't collide. Returns null on AF_UNIX (UDS connections — rate
/// limiting on a Unix socket would limit by what, the kernel's user? —
/// out of scope).
fn peerKey(addr_storage: *const c.struct_sockaddr_storage) ?[16]u8 {
    const sa: *const c.struct_sockaddr = @ptrCast(@alignCast(addr_storage));
    var key: [16]u8 = std.mem.zeroes([16]u8);
    if (sa.sa_family == c.AF_INET) {
        const sin: *const c.struct_sockaddr_in = @ptrCast(@alignCast(addr_storage));
        // v4-mapped: ::ffff:a.b.c.d → bytes 10-11 = 0xff,0xff; bytes 12-15 = v4.
        key[10] = 0xff;
        key[11] = 0xff;
        const src: [*]const u8 = @ptrCast(&sin.sin_addr.s_addr);
        @memcpy(key[12..16], src[0..4]);
        return key;
    }
    if (sa.sa_family == c.AF_INET6) {
        const sin6: *const c.struct_sockaddr_in6 = @ptrCast(@alignCast(addr_storage));
        const src: [*]const u8 = @ptrCast(&sin6.sin6_addr);
        @memcpy(&key, src[0..16]);
        return key;
    }
    return null;
}

/// Format `conn.peer_key` as an IP string for `scope["client"]` and the
/// trusted-proxy allowlist. Returns "" for UDS / unknown peers. The caller
/// owns the buffer; 64 bytes covers the longest IPv6 form.
fn peerIpString(conn: *const Connection, buf: *[64]u8) []const u8 {
    if (!conn.has_peer_key) return "";
    const key = &conn.peer_key;
    const v4_mapped = key[0] == 0 and key[1] == 0 and key[2] == 0 and key[3] == 0 and
        key[4] == 0 and key[5] == 0 and key[6] == 0 and key[7] == 0 and
        key[8] == 0 and key[9] == 0 and key[10] == 0xff and key[11] == 0xff;
    if (v4_mapped) {
        return std.fmt.bufPrint(
            buf,
            "{d}.{d}.{d}.{d}",
            .{ key[12], key[13], key[14], key[15] },
        ) catch "";
    }
    if (c.inet_ntop(c.AF_INET6, @ptrCast(key), @ptrCast(buf), @intCast(buf.len)) == null) return "";
    return std.mem.sliceTo(buf[0..], 0);
}

/// v1.14: is this connection's TCP peer allowed to supply X-Forwarded-*
/// (and have those headers used as the rate-limit key)? Default policy
/// is loopback; `*` trusts everyone; entries may be IPs or CIDR blocks.
fn peerMayProxy(conn: *const Connection) bool {
    if (!conn.has_peer_key) return false;
    const csv = g_obs.forwarded_allow_ips orelse "127.0.0.1,::1";
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t");
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;

        const slash = std.mem.indexOfScalar(u8, entry, '/');
        const base = if (slash) |i| entry[0..i] else entry;
        const prefix: u8 = if (slash) |i| blk: {
            const bits = std.fmt.parseInt(u8, entry[i + 1 ..], 10) catch continue;
            if (bits > 128) continue;
            break :blk bits;
        } else 128;

        const allowed = parseFirstForwardedIp(base) orelse continue;
        if (prefix == 128) {
            if (std.mem.eql(u8, &allowed, &conn.peer_key)) return true;
            continue;
        }
        const full = prefix / 8;
        const rem: u3 = @intCast(prefix % 8);
        if (!std.mem.eql(u8, allowed[0..full], conn.peer_key[0..full])) continue;
        if (rem == 0) return true;
        const shift: u3 = @intCast(8 - @as(u8, rem));
        const mask: u8 = @as(u8, 0xFF) << shift;
        if ((allowed[full] & mask) == (conn.peer_key[full] & mask)) return true;
    }
    return false;
}

/// 16-byte key matching the v4-mapped form `peerKey` produces. Tolerates
/// surrounding whitespace and bracketed IPv6 (`[::1]`). Returns null if
/// no parseable address is found — caller falls back to TCP peer IP.
fn parseFirstForwardedIp(value: []const u8) ?[16]u8 {
    // Take the substring before the first comma — that's the originating
    // client per RFC 7239 / de-facto X-Forwarded-For convention.
    var slice = value;
    if (std.mem.indexOfScalar(u8, slice, ',')) |i| slice = slice[0..i];
    slice = std.mem.trim(u8, slice, " \t");
    if (slice.len == 0) return null;
    // Strip optional IPv6 brackets.
    if (slice.len >= 2 and slice[0] == '[' and slice[slice.len - 1] == ']') {
        slice = slice[1 .. slice.len - 1];
    }

    var nul_buf: [64]u8 = undefined;
    if (slice.len >= nul_buf.len) return null;
    @memcpy(nul_buf[0..slice.len], slice);
    nul_buf[slice.len] = 0;

    var key: [16]u8 = std.mem.zeroes([16]u8);
    // Decide v4 vs v6 by presence of a colon — matches `isIpv6`.
    if (std.mem.indexOfScalar(u8, slice, ':') == null) {
        var v4_addr: c.struct_in_addr = undefined;
        if (c.inet_pton(c.AF_INET, &nul_buf[0], &v4_addr) != 1) return null;
        key[10] = 0xff;
        key[11] = 0xff;
        const src: [*]const u8 = @ptrCast(&v4_addr.s_addr);
        @memcpy(key[12..16], src[0..4]);
        return key;
    }
    var v6_addr: c.struct_in6_addr = undefined;
    if (c.inet_pton(c.AF_INET6, &nul_buf[0], &v6_addr) != 1) return null;
    const src: [*]const u8 = @ptrCast(&v6_addr);
    @memcpy(&key, src[0..16]);
    return key;
}

/// Find or create the rate-limit entry for `peer`. Returns a pointer
/// into `g_rl_entries`; never null (LRU-evicts on overflow). Inlined
/// callers are `rateLimitAllow` and the per-IP connection-cap path.
fn rateLimitGetEntry(peer: *const [16]u8, now_ns: i64) *RateLimitEntry {
    for (g_rl_entries[0..g_rl_count]) |*entry| {
        if (std.mem.eql(u8, &entry.peer, peer)) return entry;
    }
    if (g_rl_count < RATE_LIMIT_MAX_IPS) {
        g_rl_entries[g_rl_count] = .{
            .peer = peer.*,
            .tokens = @floatFromInt(g_limits.rate_limit_burst),
            .last_refill_ns = now_ns,
            .open_conns = 0,
        };
        const idx = g_rl_count;
        g_rl_count += 1;
        return &g_rl_entries[idx];
    }
    var oldest_idx: usize = 0;
    var oldest_ns: i64 = g_rl_entries[0].last_refill_ns;
    for (g_rl_entries[1..], 1..) |entry, i| {
        if (entry.last_refill_ns < oldest_ns) {
            oldest_ns = entry.last_refill_ns;
            oldest_idx = i;
        }
    }
    g_rl_entries[oldest_idx] = .{
        .peer = peer.*,
        .tokens = @floatFromInt(g_limits.rate_limit_burst),
        .last_refill_ns = now_ns,
        .open_conns = 0,
    };
    return &g_rl_entries[oldest_idx];
}

/// Per-IP connection acquire result. `over_cap == true` means the
/// caller should reject the new socket (peer already at the cap);
/// `entry_idx == 0xFFFF` means the limiter is disabled.
const PerIpAcquire = struct { entry_idx: u16, over_cap: bool };

/// Bump the per-peer connection counter at accept time.
fn perIpConnAcquire(peer: *const [16]u8, now_ns: i64) PerIpAcquire {
    const cap = g_limits.max_connections_per_ip;
    if (cap == 0) return .{ .entry_idx = 0xFFFF, .over_cap = false };
    const entry = rateLimitGetEntry(peer, now_ns);
    const idx_usize: usize = @intFromPtr(entry) -% @intFromPtr(&g_rl_entries[0]);
    const idx: u16 = @intCast(idx_usize / @sizeOf(RateLimitEntry));
    if (entry.open_conns >= cap) return .{ .entry_idx = idx, .over_cap = true };
    entry.open_conns += 1;
    return .{ .entry_idx = idx, .over_cap = false };
}

/// Drop a connection from the per-peer counter. No-op when index is
/// the sentinel (cap was disabled, UDS, or table evicted the slot).
fn perIpConnRelease(entry_idx: u16) void {
    if (entry_idx == 0xFFFF) return;
    const idx: usize = entry_idx;
    if (idx >= g_rl_count) return;
    if (g_rl_entries[idx].open_conns > 0) g_rl_entries[idx].open_conns -= 1;
}

/// Returns true if the request is allowed; false if it should be 429'd.
/// Implements a per-peer token bucket: refilled at `rate_per_sec` tokens
/// per second up to a `burst` ceiling. Each allowed request consumes one
/// token. New peers get a fresh `burst` allocation. When the table is
/// full, evicts the entry with the oldest `last_refill_ns` (rough LRU).
fn rateLimitAllow(peer: *const [16]u8, now_ns: i64) bool {
    const rate = g_limits.rate_limit_per_sec;
    if (rate == 0) return true;
    const burst: f32 = @floatFromInt(g_limits.rate_limit_burst);
    const rate_f: f32 = @floatFromInt(rate);

    // Linear scan. At 4096 entries this is one cache line every few
    // iterations; well under a microsecond on modern hardware.
    for (g_rl_entries[0..g_rl_count]) |*entry| {
        if (!std.mem.eql(u8, &entry.peer, peer)) continue;
        const elapsed_ns = now_ns - entry.last_refill_ns;
        const refill = rate_f * @as(f32, @floatFromInt(elapsed_ns)) / 1_000_000_000.0;
        entry.tokens = @min(burst, entry.tokens + refill);
        entry.last_refill_ns = now_ns;
        if (entry.tokens < 1.0) return false;
        entry.tokens -= 1.0;
        return true;
    }

    // Not in table. Insert (or evict + insert).
    if (g_rl_count < RATE_LIMIT_MAX_IPS) {
        g_rl_entries[g_rl_count] = .{
            .peer = peer.*,
            .tokens = burst - 1.0,
            .last_refill_ns = now_ns,
            .open_conns = 0,
        };
        g_rl_count += 1;
        return true;
    }
    // Evict oldest. Linear scan again — tolerable at 4096.
    var oldest_idx: usize = 0;
    var oldest_ns: i64 = g_rl_entries[0].last_refill_ns;
    for (g_rl_entries[1..], 1..) |entry, i| {
        if (entry.last_refill_ns < oldest_ns) {
            oldest_ns = entry.last_refill_ns;
            oldest_idx = i;
        }
    }
    g_rl_entries[oldest_idx] = .{
        .peer = peer.*,
        .tokens = burst - 1.0,
        .last_refill_ns = now_ns,
        .open_conns = 0,
    };
    return true;
}

// SIGUSR1 stats-dump request flag. The signal handler sets it; the main
// loop polls it once per iteration and emits a one-line JSON record on
// stderr. Operational diagnostic — `kill -USR1 $(pidof saltare)` to
// snapshot connection / RAM state without an HTTP probe.
var g_dump_stats: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
// SIGHUP request flag for run-time config reopen — reserved for v1.4.
// Currently unused; setting it does nothing.

// Counters driven by the maintenance tick (idle GC + malloc_trim) live in
// `Runtime.idle_ticks` (per-serve; see the Runtime struct).
const IDLE_GC_TICKS: u32 = 30; // 30 × 100 ms = 3 s of zero events
// Once this many consecutive idle ticks have passed since the last
// maintenance pass, run a GC + malloc_trim to recover heap fragmentation
// accumulated during the previous burst. Re-armed after each maintenance.
// Cheap when triggered (a few hundred microseconds for a small heap);
// skipped when traffic is steady so we never pay it on the hot path.

// Listener fd bookkeeping for the signal-driven shutdown.
var g_listen_fd: std.atomic.Value(c_int) = std.atomic.Value(c_int).init(-1);
var g_should_stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
/// Set to true by the signal handler on SIGTERM/SIGINT. Triggers the main
/// loop's graceful-drain path: stop accepting new connections, wait for
/// in-flight requests to finish, exit cleanly. A second signal arriving
/// while already draining promotes to immediate force-exit.
var g_draining: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Set by `run()`. Connections look these up at every state transition to
/// arm the appropriate timeout.
var g_timeouts: Timeouts = .{};

/// Set by `run()`. Caps checked at accept / parse / keep-alive reset.
var g_limits: Limits = .{};

/// Set by `run()`. Looked up at every dispatch (metrics_path) and every
/// completed request (access_log). When `metrics_path == null` and
/// `access_log == false` the v0.14-equivalent fast paths run unchanged.
var g_obs: Observability = .{};

/// v1.15: TLS parameters retained so SIGHUP can rebuild the context after a
/// certificate rotation. The strings point into the Python argument tuple and
/// stay alive for the whole `_core.serve` call.
const TlsReloadConfig = struct {
    cert: [*c]const u8,
    key: [*c]const u8,
    session_cache_size: u32,
    ca: [*c]const u8,
    verify_client: bool,
    ktls: bool,
    http2: bool,
    ciphers: [*c]const u8,
    min_version: [*c]const u8,
    cert_reqs: c_int,
    key_password: [*c]const u8,
    sni_csv: [*c]const u8,
};
var g_tls_reload: ?TlsReloadConfig = null;
/// Contexts replaced by a SIGHUP reload. Kept alive until shutdown so
/// in-flight TLS connections can finish handshaking on their original ctx.
var g_tls_retired: std.ArrayList(*tls.Ctx) = .empty;

pub fn configureTlsReload(
    cert: [*c]const u8,
    key: [*c]const u8,
    session_cache_size: u32,
    ca: [*c]const u8,
    verify_client: bool,
    ktls: bool,
    http2: bool,
    ciphers: [*c]const u8,
    min_version: [*c]const u8,
    cert_reqs: c_int,
    key_password: [*c]const u8,
    sni_csv: [*c]const u8,
) void {
    g_tls_reload = .{
        .cert = cert,
        .key = key,
        .session_cache_size = session_cache_size,
        .ca = ca,
        .verify_client = verify_client,
        .ktls = ktls,
        .http2 = http2,
        .ciphers = ciphers,
        .min_version = min_version,
        .cert_reqs = cert_reqs,
        .key_password = key_password,
        .sni_csv = sni_csv,
    };
}

/// v1.15: SIGHUP certificate reload. Build a new SSL_CTX from the same
/// paths; new connections use it immediately, old connections keep the
/// retired context until shutdown.
fn reloadTls() void {
    const cfg = g_tls_reload orelse return;
    const old = g_tls_ctx orelse return;
    const new_ctx = tls.newContextSni(
        cfg.cert,
        cfg.key,
        cfg.session_cache_size,
        cfg.ca,
        cfg.verify_client,
        cfg.ktls,
        cfg.http2,
        cfg.ciphers,
        cfg.min_version,
        cfg.cert_reqs,
        cfg.key_password,
        cfg.sni_csv,
    ) catch |err| {
        std.log.warn("saltare: SIGHUP TLS reload failed: {s}", .{@errorName(err)});
        return;
    };
    g_tls_retired.append(std.heap.c_allocator, old) catch {
        tls.freeContext(new_ctx);
        std.log.warn("saltare: SIGHUP TLS reload failed: out of memory", .{});
        return;
    };
    g_tls_ctx = new_ctx;
    std.log.info("saltare: SIGHUP reloaded the TLS certificate context", .{});
}

/// Access-log fd. 2 = stderr (default). When `access_log_path` is set,
/// run() open()'s the file and stores the fd here. Reset back to 2 on
/// run() exit so a follow-up serve() call doesn't write to a freed fd.
var g_access_log_fd: c_int = 2;

/// Pre-formatted `Server:` line emitted on every response. Default is
/// `"Server: saltare/<version>\r\n"`. Setting `obs.server_header` at
/// run() time replaces it (empty string → omit). Stored as a slice
/// into either the comptime default literal or a heap allocation
/// owned by run(); the latter is freed at run() exit.
var g_server_line: []const u8 = "Server: " ++ SERVER_HEADER ++ "\r\n";
var g_server_line_owned: ?[]u8 = null;

/// Number of accepted connections currently alive (i.e. created but not
/// yet destroyed). Atomic for paranoia even though the I/O loop is
/// single-threaded — keeps the pattern uniform with `g_listen_fd`.
var g_active_conns: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

// ---------------------------------------------------------------------------
// Metrics counters. All single-threaded writes from the I/O loop, atomic for
// future-proofing (multi-worker may share these via shared memory).

var g_in_flight: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
var g_total_requests: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
var g_total_bytes_sent: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
var g_total_bytes_received: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
var g_total_4xx: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
var g_total_5xx: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

// v1.4 Prometheus latency histogram. Le-buckets in seconds, encoded as
// nanoseconds for cheap integer compare against `monoNs() - request_start_ns`.
// `+Inf` is implicit (every observation increments `g_total_requests` already).
// Each bucket counts observations ≤ that bound (Prometheus cumulative
// semantics). 14 fixed buckets — covers 1 ms .. 60 s, plenty for ASGI.
const LATENCY_BUCKET_NS = [_]i64{
    1_000_000, 5_000_000, 10_000_000, 25_000_000, 50_000_000,
    100_000_000, 250_000_000, 500_000_000, 1_000_000_000,
    2_500_000_000, 5_000_000_000, 10_000_000_000, 30_000_000_000,
    60_000_000_000,
};
const LATENCY_BUCKET_LE_S = [_][]const u8{
    "0.001", "0.005", "0.01", "0.025", "0.05",
    "0.1",   "0.25",  "0.5",  "1",     "2.5",
    "5",     "10",    "30",   "60",
};
var g_latency_buckets: [LATENCY_BUCKET_NS.len]std.atomic.Value(u64) = blk: {
    var arr: [LATENCY_BUCKET_NS.len]std.atomic.Value(u64) = undefined;
    for (&arr) |*slot| slot.* = std.atomic.Value(u64).init(0);
    break :blk arr;
};
var g_latency_sum_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

// v1.5 response-compression metrics. The dispatcher (Python) calls
// `_core.compression_metric_inc(encoding, bytes_in, bytes_out)` after
// every successful encode and `_core.compression_metric_skip(reason)`
// when a candidate response is passed through identity. Atomics live
// in Zig so the `/metrics` scrape path doesn't acquire the GIL.
//
// Encoding is one of `gzip` / `br` / `zstd`; skip-reason is one of
// `small_body` (under min-bytes), `non_compressible` (content-type
// not in the whitelist), `encoder_unavailable` (libbrotli/libzstd
// missing), `not_smaller` (encoded payload was bigger than raw).
pub var g_comp_bytes_in_gzip: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_bytes_out_gzip: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_count_gzip: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_bytes_in_br: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_bytes_out_br: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_count_br: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_bytes_in_zstd: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_bytes_out_zstd: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_count_zstd: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_skip_small: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_skip_noncomp: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_skip_unavail: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_comp_skip_not_smaller: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

// v1.6 TLS observability. Incremented in `doHandshake` on success.
// `g_tls_session_reuse_total` tracks how many of those handshakes
// short-circuited via the OpenSSL session cache — direct evidence of
// whether `--tls-session-cache-size` is paying its keep. Always emitted
// when TLS is enabled (g_tls_ctx != null) regardless of whether the
// session cache flag was set, so a zero counter is itself informative.
pub var g_tls_handshakes_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_tls_session_reuse_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

// v1.6 PROXY-protocol counters. Same shape as TLS: only emitted when
// `proxy_protocol` is on, so a missing line on /metrics confirms the
// feature is off. `accepted` counts headers that parsed cleanly;
// `rejected` counts connections closed because the first 12 bytes
// didn't match either a v1 ASCII line or a v2 binary signature.
pub var g_proxy_proto_accepted_v1_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_proxy_proto_accepted_v2_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub var g_proxy_proto_rejected_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

pub fn compressionMetricInc(encoding: []const u8, bytes_in: u64, bytes_out: u64) void {
    if (std.mem.eql(u8, encoding, "gzip")) {
        _ = g_comp_bytes_in_gzip.fetchAdd(bytes_in, .seq_cst);
        _ = g_comp_bytes_out_gzip.fetchAdd(bytes_out, .seq_cst);
        _ = g_comp_count_gzip.fetchAdd(1, .seq_cst);
    } else if (std.mem.eql(u8, encoding, "br")) {
        _ = g_comp_bytes_in_br.fetchAdd(bytes_in, .seq_cst);
        _ = g_comp_bytes_out_br.fetchAdd(bytes_out, .seq_cst);
        _ = g_comp_count_br.fetchAdd(1, .seq_cst);
    } else if (std.mem.eql(u8, encoding, "zstd")) {
        _ = g_comp_bytes_in_zstd.fetchAdd(bytes_in, .seq_cst);
        _ = g_comp_bytes_out_zstd.fetchAdd(bytes_out, .seq_cst);
        _ = g_comp_count_zstd.fetchAdd(1, .seq_cst);
    }
}

/// v1.6: Python-callable graceful-shutdown trigger. Pytest fixtures use
/// it to tear down test-spawned daemon threads cleanly between tests —
/// before this hook, each `_serve()` helper left its `_core.serve()`
/// thread running until process exit, accumulating dozens of concurrent
/// servers that race on shared globals (g_obs, atomics, listen fd). The
/// race only surfaces under stricter allocators (musllinux on cibuildwheel),
/// but it was always present. Same effect as SIGTERM: drains in-flight,
/// exits the I/O loop, lets `serve()` return so the host thread terminates.
pub fn requestShutdown() void {
    g_draining.store(true, .seq_cst);
}

pub fn compressionMetricSkip(reason: []const u8) void {
    if (std.mem.eql(u8, reason, "small_body")) {
        _ = g_comp_skip_small.fetchAdd(1, .seq_cst);
    } else if (std.mem.eql(u8, reason, "non_compressible")) {
        _ = g_comp_skip_noncomp.fetchAdd(1, .seq_cst);
    } else if (std.mem.eql(u8, reason, "encoder_unavailable")) {
        _ = g_comp_skip_unavail.fetchAdd(1, .seq_cst);
    } else if (std.mem.eql(u8, reason, "not_smaller")) {
        _ = g_comp_skip_not_smaller.fetchAdd(1, .seq_cst);
    }
}

fn resetMetrics() void {
    g_in_flight.store(0, .seq_cst);
    g_total_requests.store(0, .seq_cst);
    g_total_bytes_sent.store(0, .seq_cst);
    g_total_bytes_received.store(0, .seq_cst);
    g_total_4xx.store(0, .seq_cst);
    g_total_5xx.store(0, .seq_cst);
    for (&g_latency_buckets) |*slot| slot.store(0, .seq_cst);
    g_latency_sum_ns.store(0, .seq_cst);
    g_tls_handshakes_total.store(0, .seq_cst);
    g_tls_session_reuse_total.store(0, .seq_cst);
    g_proxy_proto_accepted_v1_total.store(0, .seq_cst);
    g_proxy_proto_accepted_v2_total.store(0, .seq_cst);
    g_proxy_proto_rejected_total.store(0, .seq_cst);
}

/// Set by `run` when TLS is enabled. Lives only for the duration of one
/// `serve()` call. Each accepted connection wraps its fd with a fresh SSL
/// derived from this context.
var g_tls_ctx: ?*tls.Ctx = null;
/// v1.5: kTLS — when set, sendfile-over-HTTPS is allowed because
/// OpenSSL has handed cipher state to the kernel and the socket fd
/// emits TLS records on raw `sendfile(2)`/`write(2)`. Plain-HTTP +
/// userspace-TLS deployments leave this at `false` (no behaviour
/// change vs v1.4).
var g_ktls_enabled: bool = false;

/// v1.11 PEP 684 groundwork — per-interpreter / per-serve runtime state.
///
/// These four were process-global `var`s. They are the ones that genuinely
/// CANNOT be shared across sub-interpreters: the two connection lists are
/// mutated without atomics (a data race if two interpreter threads touched
/// them), and the loop-timing counters are per-event-loop. One `Runtime`
/// lives on each serve() call's stack; the owning `Loop` points at it
/// (`loop.runtime`) and every `Connection` carries a `*Runtime`, so both the
/// loop-driven paths and `Connection.destroy` (which has no `loop`) reach it.
///
/// The metrics atomics and read-only config remain process-global on purpose:
/// atomics are thread-safe and sharing them yields unified process-wide
/// `/metrics` (better than per-worker), and config is set once before any
/// worker thread starts.
const Runtime = struct {
    /// Head of the doubly-linked list of stalled connections. A connection is
    /// stalled when its in-flight HTTP dispatch's Task is parked on something
    /// not driven by socket I/O (framework setup chains spanning awaits).
    stalled_head: ?*Connection = null,
    /// Singly-linked list of live WebSocket connections. `drainWsOutbound`
    /// walks it each pump tick to flush server-pushed frames queued into
    /// `_WsState.outgoing` without inbound socket activity.
    ws_head: ?*Connection = null,
    /// v1.15: connections with at least one RFC 8441 WebSocket stream.
    /// Drained on the same periodic pump as HTTP/1.1 WS connections.
    h2_ws_head: ?*Connection = null,
    /// Consecutive idle ticks, for the idle GC/trim heuristic.
    idle_ticks: u32 = 0,
    /// monotonic-ns timestamp of the last WebSocket pump.
    last_ws_pump_ns: i64 = 0,
};

/// Fetch the per-serve `Runtime` from a `Loop`. Only valid after serve() has
/// set `loop.runtime`; every code path that calls this runs inside serve().
inline fn loopRuntime(loop: *eventloop.Loop) *Runtime {
    return @ptrCast(@alignCast(loop.runtime.?));
}

// v1.7.1 — count of live WebSocket connections. When non-zero the
// main loop calls `bridge.httpGlobalPump()` every WS_PUMP_INTERVAL_NS
// regardless of inbound traffic so Channels' `channel_layer.group_send`
// (which queues a message but doesn't otherwise touch the socket)
// reaches the consumer's `await receive_queue.get()`. Daphne keeps a
// `loop.run_forever()` thread; saltare's per-event pump model needs
// this explicit heartbeat.
pub var g_ws_conns: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
/// Floor for `ws_pump_interval_ms` to keep pathological configs
/// from spinning the worker thread at >100 Hz.
const WS_PUMP_MIN_INTERVAL_MS: u32 = 10;

/// CLOCK_MONOTONIC nanoseconds. Wraps the libc call inline so the cost
/// of a metrics scrape is dominated by the formatting, not by Zig
/// indirection. Off the hot path when `access_log` is off (we only call
/// it on request start/end then).
///
/// Zig's translate-c reports `struct timespec` as opaque under
/// musllinux (musl's `time.h` only forward-declares it; the body
/// lives in `bits/types/struct_timespec.h` and isn't always pulled
/// in transitively). Manylinux/glibc inlines it directly. The
/// extern struct + `clock_gettime` declaration below works on both
/// libcs — same x86_64 layout: `time_t` is `c_long`, `tv_nsec` is
/// `c_long`.
const Timespec = extern struct {
    tv_sec: c_long,
    tv_nsec: c_long,
};
extern fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;
// v1.12 (macOS): same Darwin clock-id fix as timer.zig — CLOCK_MONOTONIC
// is 6 there, 1 on Linux. monoNs feeds timeouts, rate limiting, WS
// keepalive and the access log, so all of those read garbage before this.
const CLOCK_MONOTONIC_COMPAT: c_int = if (builtin.os.tag == .macos) 6 else 1;

fn monoNs() i64 {
    var ts: Timespec = undefined;
    _ = clock_gettime(CLOCK_MONOTONIC_COMPAT, &ts);
    return @as(i64, @intCast(ts.tv_sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.tv_nsec));
}

/// Parse the status code out of a wire response prefix `"HTTP/1.x NNN ..."`.
/// Returns 0 if the prefix isn't recognisable. We read the status from the
/// raw bytes (not from a Python-side struct field) so the metrics counters
/// and the access log don't need a bridge round-trip.
fn parseStatus(chunks: []const u8) u16 {
    if (chunks.len < 12) return 0;
    if (!std.mem.startsWith(u8, chunks, "HTTP/1.")) return 0;
    if (chunks[8] != ' ') return 0;
    return std.fmt.parseInt(u16, chunks[9..12], 10) catch 0;
}

/// Bounded JSON builder backed by a stack buffer. The access log is
/// strictly bounded by request metadata (method, path, status, headers
/// like User-Agent), so a 4 KiB buffer covers every realistic case
/// without allocations. Overflow is silent — we'd rather drop a single
/// log line than fail a request.
const LogBuf = struct {
    buf: [4096]u8 = undefined,
    pos: usize = 0,
    overflow: bool = false,

    fn appendByte(self: *LogBuf, b: u8) void {
        if (self.overflow) return;
        if (self.pos >= self.buf.len) {
            self.overflow = true;
            return;
        }
        self.buf[self.pos] = b;
        self.pos += 1;
    }

    fn appendSlice(self: *LogBuf, s: []const u8) void {
        if (self.overflow) return;
        if (self.pos + s.len > self.buf.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buf[self.pos .. self.pos + s.len], s);
        self.pos += s.len;
    }

    fn printFmt(self: *LogBuf, comptime fmt: []const u8, args: anytype) void {
        if (self.overflow) return;
        const out = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch {
            self.overflow = true;
            return;
        };
        self.pos += out.len;
    }

    /// Append a JSON-quoted string. Strict escaping of `"`, `\`, control
    /// chars, and any non-ASCII byte (rendered `\u00XX`) so user-supplied
    /// header values can never break the line format.
    fn appendJsonString(self: *LogBuf, raw: []const u8) void {
        self.appendByte('"');
        for (raw) |byte| {
            switch (byte) {
                '"' => self.appendSlice("\\\""),
                '\\' => self.appendSlice("\\\\"),
                '\n' => self.appendSlice("\\n"),
                '\r' => self.appendSlice("\\r"),
                '\t' => self.appendSlice("\\t"),
                0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F, 0x7F...0xFF => {
                    var b6: [6]u8 = undefined;
                    const out = std.fmt.bufPrint(&b6, "\\u00{x:0>2}", .{byte}) catch unreachable;
                    self.appendSlice(out);
                },
                else => self.appendByte(byte),
            }
        }
        self.appendByte('"');
    }
};

// Local time helpers. `localtime_r` is POSIX, available on glibc + musl.
// We use it to render the access-log timestamp in the operator's local
// timezone — matches what they see on the host machine without forcing
// a UTC mental translation. `struct tm` layout is x86_64 / aarch64
// stable across both libcs; we only read the date/time fields.
const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};
extern fn localtime_r(t: *const c_long, result: *Tm) ?*Tm;

/// v1.7.1 — WebSocket access-log line. Same date+time prefix and
/// `[TOKEN] [URL] [STATUS] [BYTES]` shape as the HTTP variant, only
/// the method-slot becomes `WS-CONNECT` / `WS-CLOSE`. Daphne logs
/// `WSCONNECTING / WSCONNECT / WSDISCONNECT`; we collapse to two
/// events (post-101 = WS-CONNECT, post-teardown = WS-CLOSE) which
/// is what operators actually need to spot lifecycle issues.
/// `kind` is the bracketed label, `code` is the WS close code on
/// teardown (0 for connect events), `bytes_sent` is the cumulative
/// write_buf bytes drained over the connection's lifetime.
fn emitWsAccessLog(conn: *Connection, kind: []const u8, code: u16, bytes_sent: u64) void {
    if (!g_obs.access_log) return;
    // Path source priority: cached `ws_log_path` (set at upgrade time and
    // kept across the connection's lifetime) over `conn.parsed.target`.
    // `wsAfterWrite` clears `parsed` to reuse the buffer between WS
    // frames, so a destroy() that fires post-upgrade would otherwise
    // see `parsed == null` and skip the log line entirely.
    const target: []const u8 = if (conn.data.websocket.log_path) |p|
        p
    else if (conn.parsed) |req|
        req.target()
    else
        return;
    for (g_obs.access_log_exclude) |skip_path| {
        if (std.mem.eql(u8, target, skip_path)) return;
    }

    var log: LogBuf = .{};
    var unix_now: c_long = @intCast(c.time(null));
    var tm: Tm = undefined;
    if (localtime_r(&unix_now, &tm) != null) {
        log.printFmt("{d:0>2}/{d:0>2}/{d}:{d:0>2}:{d:0>2}:{d:0>2} ", .{
            @as(u32, @intCast(tm.tm_mday)),
            @as(u32, @intCast(tm.tm_mon + 1)),
            @as(u32, @intCast(tm.tm_year + 1900)),
            @as(u32, @intCast(tm.tm_hour)),
            @as(u32, @intCast(tm.tm_min)),
            @as(u32, @intCast(tm.tm_sec)),
        });
    }
    log.appendByte('[');
    log.appendSlice(kind);
    log.appendSlice("] [");
    log.appendSlice(target);
    log.printFmt("] [{d}] [{d}]\n", .{ code, bytes_sent });
    if (!log.overflow) _ = c.write(g_access_log_fd, &log.buf, log.pos);
}

fn emitAccessLog(conn: *Connection) void {
    const req = conn.parsed orelse return;

    // v1.6 path filter — skip the log line when the request-target matches
    // an operator-supplied exclude entry exactly. Linear scan; the list is
    // typically <10 entries (the Zig-intercepted endpoints).
    for (g_obs.access_log_exclude) |skip_path| {
        if (std.mem.eql(u8, req.target(), skip_path)) return;
    }

    var log: LogBuf = .{};

    // v1.6.1: human-readable line format —
    //     DD/MM/YYYY:HH:MM:SS [METHOD] [URL] [STATUS] [BYTES]
    // Replaces the v0.15 JSON shape. Easier to grep / awk / paste into
    // an issue; status / bytes are still parseable with `sed`.
    var unix_now: c_long = @intCast(c.time(null));
    var tm: Tm = undefined;
    if (localtime_r(&unix_now, &tm) != null) {
        log.printFmt("{d:0>2}/{d:0>2}/{d}:{d:0>2}:{d:0>2}:{d:0>2} ", .{
            @as(u32, @intCast(tm.tm_mday)),
            @as(u32, @intCast(tm.tm_mon + 1)),
            @as(u32, @intCast(tm.tm_year + 1900)),
            @as(u32, @intCast(tm.tm_hour)),
            @as(u32, @intCast(tm.tm_min)),
            @as(u32, @intCast(tm.tm_sec)),
        });
    }
    log.appendByte('[');
    log.appendSlice(req.method());
    log.appendSlice("] [");
    log.appendSlice(req.target());
    log.printFmt("] [{d}] [{d}]\n", .{ conn.response_status, conn.bytes_sent });

    if (!log.overflow) {
        // Single write(2) keeps the line atomic from the kernel's view —
        // partial interleaving with other workers' lines is impossible
        // even without explicit locking.
        _ = c.write(g_access_log_fd, &log.buf, log.pos);
    }
}

fn updateStatusCounters(status: u16) void {
    if (status >= 400 and status < 500) _ = g_total_4xx.fetchAdd(1, .seq_cst);
    if (status >= 500 and status < 600) _ = g_total_5xx.fetchAdd(1, .seq_cst);
}

/// End-of-request hook: decrement the in-flight gauge if dispatch was ever
/// started, bump status-class counters, emit the access log line. Safe to
/// call from any "the response just finished" path (drain to close, drain
/// to keep-alive reset, sendStatus → close). Idempotent: a second call on
/// the same connection is a no-op because `request_in_flight` is cleared.
fn finishRequest(conn: *Connection) void {
    if (conn.request_in_flight) {
        _ = g_in_flight.fetchSub(1, .seq_cst);
        conn.request_in_flight = false;
    }
    updateStatusCounters(conn.response_status);
    if (g_obs.latency_histogram and conn.request_start_ns != 0) {
        const elapsed = monoNs() - conn.request_start_ns;
        if (elapsed >= 0) {
            _ = g_latency_sum_ns.fetchAdd(@intCast(elapsed), .seq_cst);
            for (LATENCY_BUCKET_NS, 0..) |bound, i| {
                if (elapsed <= bound) {
                    _ = g_latency_buckets[i].fetchAdd(1, .seq_cst);
                }
            }
        }
    }
    if (g_obs.access_log and conn.parsed != null) emitAccessLog(conn);
    // v1.11: tear down the per-stream HTTP/2 response transcoder so the next
    // stream on a kept-alive H2 connection starts from a clean state.
    if (conn.h2_resp) |tc| {
        tc.deinit();
        conn.allocator.destroy(tc);
        conn.h2_resp = null;
    }
}

/// Read the cgroup memory limit (in bytes) from cgroup v2's
/// `/sys/fs/cgroup/memory.max` or v1's `memory.limit_in_bytes`. v2 is
/// preferred because k8s ≥ 1.25 / Docker default to it. Returns null
/// when no limit is set ("max" in v2, or absent file). v1.4 helper —
/// used to auto-tune `max_concurrent_connections` when the operator
/// didn't configure one explicitly.
fn readCgroupMemoryLimitBytes() ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    const paths = [_][:0]const u8{
        "/sys/fs/cgroup/memory.max",
        "/sys/fs/cgroup/memory/memory.limit_in_bytes",
    };
    for (paths) |path| {
        const fd = c.open(path.ptr, c.O_RDONLY);
        if (fd < 0) continue;
        defer _ = c.close(fd);
        var buf: [64]u8 = undefined;
        const n = c.read(fd, &buf, buf.len - 1);
        if (n <= 0) continue;
        var len: usize = @intCast(n);
        while (len > 0 and (buf[len - 1] == '\n' or buf[len - 1] == ' ')) len -= 1;
        const txt = buf[0..len];
        // v2 reports "max" when no cap is set.
        if (std.mem.eql(u8, txt, "max")) continue;
        // v1 reports a giant number (~int64 max) when no cap.
        const value = std.fmt.parseInt(u64, txt, 10) catch continue;
        if (value >= std.math.maxInt(u64) / 2) continue;
        return value;
    }
    return null;
}

/// Read VmRSS (resident set) from `/proc/self/status`. Best-effort: any
/// parse failure returns 0 so the metric still renders. Uses libc
/// directly because Zig 0.16's `std.posix.open` is absent.
///
/// v1.12 (macOS): delegates to `task_info`, so
/// `process_resident_memory_bytes` reports a real number there instead of
/// the hard 0 it used to.
fn readVmRssBytes() u64 {
    if (comptime builtin.os.tag == .macos) {
        return procstats_darwin.rssBytes();
    }
    const fd = c.open("/proc/self/status", c.O_RDONLY);
    if (fd < 0) return 0;
    defer _ = c.close(fd);
    var buf: [4096]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return 0;
    const data = buf[0..@intCast(n)];
    const idx = std.mem.indexOf(u8, data, "VmRSS:") orelse return 0;
    const tail = data[idx + "VmRSS:".len ..];
    var start: usize = 0;
    while (start < tail.len and (tail[start] == ' ' or tail[start] == '\t')) start += 1;
    var num_end: usize = start;
    while (num_end < tail.len and std.ascii.isDigit(tail[num_end])) num_end += 1;
    const kib = std.fmt.parseInt(u64, tail[start..num_end], 10) catch return 0;
    return kib * 1024;
}

/// Count open file descriptors by listing `/proc/self/fd` on Linux, or
/// `proc_pidinfo(PROC_PIDLISTFDS)` on macOS (v1.12 — it used to report 0
/// there). Best-effort: returns 0 on any error. Used by the `/metrics`
/// `process_open_fds` gauge.
fn readOpenFds() u64 {
    if (comptime builtin.os.tag == .macos) {
        return procstats_darwin.openFds();
    }
    if (comptime builtin.os.tag != .linux) return 0;
    const dir = c.opendir("/proc/self/fd") orelse return 0;
    defer _ = c.closedir(dir);
    var count: u64 = 0;
    while (c.readdir(dir)) |entry| {
        const name_ptr: [*:0]const u8 = @ptrCast(&entry.*.d_name[0]);
        const name = std.mem.span(name_ptr);
        if (name.len == 0 or name[0] == '.') continue; // skip . and ..
        count += 1;
    }
    // -1 for the opendir fd itself which is in the listing.
    return if (count > 0) count - 1 else 0;
}

/// CPU time consumed (user + kernel) since process start, in seconds.
/// Reads `/proc/self/stat` field 14 (utime) + 15 (stime), both in
/// clock ticks. `_SC_CLK_TCK` (typically 100) converts to seconds.
///
/// v1.12 (macOS): there is no /proc, so this uses `getrusage(RUSAGE_SELF)`
/// there. Same scope (process-wide) and same units, so the series means
/// the same thing on both platforms.
fn readCpuSeconds() f64 {
    if (comptime builtin.os.tag == .macos) {
        return procstats_darwin.cpuSeconds();
    }
    if (comptime builtin.os.tag != .linux) return 0.0;
    const fd = c.open("/proc/self/stat", c.O_RDONLY);
    if (fd < 0) return 0.0;
    defer _ = c.close(fd);
    var buf: [4096]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return 0.0;
    const data = buf[0..@intCast(n)];
    // Field separators are spaces, but the comm field (field 2) can
    // contain spaces inside parens. Skip past the closing paren first.
    const close_paren = std.mem.lastIndexOfScalar(u8, data, ')') orelse return 0.0;
    const tail = data[close_paren + 2 ..]; // skip ") "
    var iter = std.mem.tokenizeScalar(u8, tail, ' ');
    // After the comm + state field, utime is field 14 in the original
    // numbering which is field 12 of `tail`.
    var idx: usize = 0;
    var utime: u64 = 0;
    var stime: u64 = 0;
    while (iter.next()) |tok| : (idx += 1) {
        // tail starts at the state char (field 3 in original).
        if (idx == 11) utime = std.fmt.parseInt(u64, tok, 10) catch return 0.0;
        if (idx == 12) {
            stime = std.fmt.parseInt(u64, tok, 10) catch return 0.0;
            break;
        }
    }
    const ticks = utime + stime;
    const hz: u64 = @intCast(c.sysconf(c._SC_CLK_TCK));
    if (hz == 0) return 0.0;
    return @as(f64, @floatFromInt(ticks)) / @as(f64, @floatFromInt(hz));
}

/// Process start time as seconds-since-epoch. Mirrors Prometheus
/// client convention `process_start_time_seconds`. Linux-only.
fn readStartTimeSeconds() f64 {
    return @as(f64, @floatFromInt(g_process_start_unix_secs.load(.seq_cst)));
}

var g_process_start_unix_secs: std.atomic.Value(i64) = std.atomic.Value(i64).init(0);

/// Build a Prometheus-format text dump of saltare's counters and write it
/// to the connection. Bypasses the bridge entirely — the user app never
/// sees the request, so there's no Python overhead per scrape.
fn serveMetrics(loop: *eventloop.Loop, conn: *Connection) void {
    var body_buf: [8192]u8 = undefined;
    var body_len: usize = 0;

    const sections = .{
        .{ "# HELP saltare_open_connections Currently accepted connections held open.\n", {} },
        .{ "# TYPE saltare_open_connections gauge\n", {} },
    };
    _ = sections;

    // Build body via repeated bufPrint cursor.
    const w = struct {
        buf: []u8,
        pos: *usize,

        fn write(self: @This(), comptime fmt: []const u8, args: anytype) void {
            const out = std.fmt.bufPrint(self.buf[self.pos.*..], fmt, args) catch return;
            self.pos.* += out.len;
        }
    }{ .buf = &body_buf, .pos = &body_len };

    const open_conns = g_active_conns.load(.seq_cst);
    const in_flight = g_in_flight.load(.seq_cst);
    const total_reqs = g_total_requests.load(.seq_cst);
    const total_4xx = g_total_4xx.load(.seq_cst);
    const total_5xx = g_total_5xx.load(.seq_cst);
    const total_bytes_sent = g_total_bytes_sent.load(.seq_cst);
    const total_bytes_recv = g_total_bytes_received.load(.seq_cst);
    const rss_bytes: u64 = readVmRssBytes();

    w.write(
        \\# HELP saltare_open_connections Currently accepted connections held open.
        \\# TYPE saltare_open_connections gauge
        \\saltare_open_connections {d}
        \\# HELP saltare_in_flight_requests HTTP requests being dispatched right now.
        \\# TYPE saltare_in_flight_requests gauge
        \\saltare_in_flight_requests {d}
        \\# HELP saltare_requests_total HTTP requests fully served since startup.
        \\# TYPE saltare_requests_total counter
        \\saltare_requests_total {d}
        \\# HELP saltare_responses_4xx_total Total 4xx responses emitted.
        \\# TYPE saltare_responses_4xx_total counter
        \\saltare_responses_4xx_total {d}
        \\# HELP saltare_responses_5xx_total Total 5xx responses emitted.
        \\# TYPE saltare_responses_5xx_total counter
        \\saltare_responses_5xx_total {d}
        \\# HELP saltare_bytes_sent_total Bytes written to client sockets.
        \\# TYPE saltare_bytes_sent_total counter
        \\saltare_bytes_sent_total {d}
        \\# HELP saltare_bytes_received_total Bytes read from client sockets.
        \\# TYPE saltare_bytes_received_total counter
        \\saltare_bytes_received_total {d}
        \\# HELP saltare_process_resident_memory_bytes RSS of the worker, from /proc/self/status (Linux) or proc_pidinfo (macOS).
        \\# TYPE saltare_process_resident_memory_bytes gauge
        \\saltare_process_resident_memory_bytes {d}
        \\# HELP process_open_fds Open file descriptors. Prom client convention.
        \\# TYPE process_open_fds gauge
        \\process_open_fds {d}
        \\# HELP process_start_time_seconds Seconds since epoch when the process started.
        \\# TYPE process_start_time_seconds gauge
        \\process_start_time_seconds {d}
        \\# HELP saltare_health_state 0=healthy, 1=draining (SIGTERM received).
        \\# TYPE saltare_health_state gauge
        \\saltare_health_state {d}
        \\
    , .{
        open_conns,
        in_flight,
        total_reqs,
        total_4xx,
        total_5xx,
        total_bytes_sent,
        total_bytes_recv,
        rss_bytes,
        readOpenFds(),
        @as(i64, @intFromFloat(readStartTimeSeconds())),
        @as(u32, if (g_draining.load(.seq_cst)) 1 else 0),
    });

    // process_cpu_seconds_total — separate format to keep float precision.
    {
        const cpu_secs = readCpuSeconds();
        const whole: u64 = @intFromFloat(cpu_secs);
        const frac: u64 = @intFromFloat((cpu_secs - @as(f64, @floatFromInt(whole))) * 1_000_000.0);
        w.write(
            "# HELP process_cpu_seconds_total CPU time used by this process (user + kernel) in seconds.\n" ++
                "# TYPE process_cpu_seconds_total counter\n" ++
                "process_cpu_seconds_total {d}.{d:0>6}\n",
            .{ whole, frac },
        );
    }

    // v1.4 latency histogram. Emitted only when the operator opted in;
    // saves 14 bucket lines + sum + count + 2 HELP/TYPE lines (~700 B
    // wire) per scrape on installs that don't need it.
    if (g_obs.latency_histogram) {
        w.write(
            \\# HELP saltare_request_duration_seconds Wall-clock request latency, in seconds.
            \\# TYPE saltare_request_duration_seconds histogram
            \\
        , .{});
        for (LATENCY_BUCKET_LE_S, 0..) |le, i| {
            const count = g_latency_buckets[i].load(.seq_cst);
            w.write("saltare_request_duration_seconds_bucket{{le=\"{s}\"}} {d}\n", .{ le, count });
        }
        const sum_ns = g_latency_sum_ns.load(.seq_cst);
        // Count == total_reqs (every finished request increments both).
        w.write("saltare_request_duration_seconds_bucket{{le=\"+Inf\"}} {d}\n", .{total_reqs});
        // Render sum as fixed seconds with 6-decimal precision (microsecond
        // resolution). Avoids pulling in a float fmt path; integer math.
        const sum_us = sum_ns / 1000;
        w.write("saltare_request_duration_seconds_sum {d}.{d:0>6}\n", .{ sum_us / 1_000_000, sum_us % 1_000_000 });
        w.write("saltare_request_duration_seconds_count {d}\n", .{total_reqs});
    }

    // v1.5 response-compression metrics. Always emitted when the
    // operator opted into any encoder; the labels are populated only
    // by the codec that ran, so a gzip-only deployment shows zero
    // counters for `br` / `zstd`. Same shape as nginx's stub_status:
    // helps verify "is the feature actually doing work" at a glance.
    if (g_obs.metrics_path != null and (
        g_comp_count_gzip.load(.seq_cst) +
        g_comp_count_br.load(.seq_cst) +
        g_comp_count_zstd.load(.seq_cst) +
        g_comp_skip_small.load(.seq_cst) +
        g_comp_skip_noncomp.load(.seq_cst) +
        g_comp_skip_unavail.load(.seq_cst) +
        g_comp_skip_not_smaller.load(.seq_cst)) > 0)
    {
        w.write(
            \\# HELP saltare_response_compression_total Successful response encodes by codec.
            \\# TYPE saltare_response_compression_total counter
            \\saltare_response_compression_total{{encoding="gzip"}} {d}
            \\saltare_response_compression_total{{encoding="br"}} {d}
            \\saltare_response_compression_total{{encoding="zstd"}} {d}
            \\# HELP saltare_response_compression_bytes_in_total Pre-encode body bytes.
            \\# TYPE saltare_response_compression_bytes_in_total counter
            \\saltare_response_compression_bytes_in_total{{encoding="gzip"}} {d}
            \\saltare_response_compression_bytes_in_total{{encoding="br"}} {d}
            \\saltare_response_compression_bytes_in_total{{encoding="zstd"}} {d}
            \\# HELP saltare_response_compression_bytes_out_total Post-encode body bytes.
            \\# TYPE saltare_response_compression_bytes_out_total counter
            \\saltare_response_compression_bytes_out_total{{encoding="gzip"}} {d}
            \\saltare_response_compression_bytes_out_total{{encoding="br"}} {d}
            \\saltare_response_compression_bytes_out_total{{encoding="zstd"}} {d}
            \\# HELP saltare_response_compression_skipped_total Encode-candidate responses passed through identity.
            \\# TYPE saltare_response_compression_skipped_total counter
            \\saltare_response_compression_skipped_total{{reason="small_body"}} {d}
            \\saltare_response_compression_skipped_total{{reason="non_compressible"}} {d}
            \\saltare_response_compression_skipped_total{{reason="encoder_unavailable"}} {d}
            \\saltare_response_compression_skipped_total{{reason="not_smaller"}} {d}
            \\
        , .{
            g_comp_count_gzip.load(.seq_cst),
            g_comp_count_br.load(.seq_cst),
            g_comp_count_zstd.load(.seq_cst),
            g_comp_bytes_in_gzip.load(.seq_cst),
            g_comp_bytes_in_br.load(.seq_cst),
            g_comp_bytes_in_zstd.load(.seq_cst),
            g_comp_bytes_out_gzip.load(.seq_cst),
            g_comp_bytes_out_br.load(.seq_cst),
            g_comp_bytes_out_zstd.load(.seq_cst),
            g_comp_skip_small.load(.seq_cst),
            g_comp_skip_noncomp.load(.seq_cst),
            g_comp_skip_unavail.load(.seq_cst),
            g_comp_skip_not_smaller.load(.seq_cst),
        });
    }

    // v1.6 TLS observability. Emitted whenever TLS is configured for
    // this worker (g_tls_ctx != null), even at zero counts — a healthy
    // tls_handshakes_total at non-zero requests_total proves connections
    // are actually doing TLS, not falling through to plaintext.
    if (g_tls_ctx != null) {
        w.write(
            \\# HELP saltare_tls_handshakes_total Successful TLS handshakes since startup.
            \\# TYPE saltare_tls_handshakes_total counter
            \\saltare_tls_handshakes_total {d}
            \\# HELP saltare_tls_session_reuse_total Handshakes that reused a cached session (RFC 5077 / 8446 PSK).
            \\# TYPE saltare_tls_session_reuse_total counter
            \\saltare_tls_session_reuse_total {d}
            \\
        , .{
            g_tls_handshakes_total.load(.seq_cst),
            g_tls_session_reuse_total.load(.seq_cst),
        });
    }

    // v1.6 PROXY-protocol counters. Emitted only when the operator has
    // `--proxy-protocol` enabled — a missing line on /metrics confirms
    // the feature is off, not just inactive.
    if (g_obs.proxy_protocol) {
        w.write(
            \\# HELP saltare_proxy_protocol_accepted_total Connections that arrived with a parsed PROXY-protocol header.
            \\# TYPE saltare_proxy_protocol_accepted_total counter
            \\saltare_proxy_protocol_accepted_total{{version="v1"}} {d}
            \\saltare_proxy_protocol_accepted_total{{version="v2"}} {d}
            \\
        , .{
            g_proxy_proto_accepted_v1_total.load(.seq_cst),
            g_proxy_proto_accepted_v2_total.load(.seq_cst),
        });
    }

    // v1.6 OpenMetrics EOF marker (RFC for OpenMetrics 1.0). Both
    // Prometheus 2.x scrape paths accept it; OpenMetrics-strict tooling
    // (openmetrics-client, m3) requires it. Cheap — three bytes.
    w.write("# EOF\n", .{});

    var head_buf: [512]u8 = undefined;
    const head = std.fmt.bufPrint(
        &head_buf,
        "HTTP/1.1 200 OK\r\n" ++
            "{s}" ++
            "Content-Type: text/plain; version=0.0.4\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: keep-alive\r\n" ++
            "\r\n",
        .{ g_server_line, body_len },
    ) catch {
        sendStatus(loop, conn, 500, "Internal Server Error");
        return;
    };

    const total_len = head.len + body_len;
    const heap = conn.allocator.alloc(u8, total_len) catch {
        sendStatus(loop, conn, 503, "Service Unavailable");
        return;
    };
    @memcpy(heap[0..head.len], head);
    @memcpy(heap[head.len..], body_buf[0..body_len]);

    if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
    conn.write_buf = heap;
    conn.write_pos = 0;
    conn.state = .writing;
    conn.keep_alive = conn.parsed.?.wantsKeepAlive();
    conn.response_status = 200;
    conn.armTimer(g_timeouts.write_secs);

    loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    doWrite(loop, conn);
}

/// Fixed-body 200 response intercepted in Zig — used for the health
/// endpoint so k8s-style probes don't pay the full ASGI dispatch cost.
/// `keep_alive` follows the request's preference; `body` is copied into
/// the heap-allocated wire buffer along with the status line.
fn serveFixedBody(
    loop: *eventloop.Loop,
    conn: *Connection,
    status: u16,
    reason: []const u8,
    content_type: []const u8,
    body: []const u8,
    extra_headers: []const u8,
) void {
    const ka = conn.parsed.?.wantsKeepAlive();
    const conn_line: []const u8 = if (ka) "keep-alive" else "close";
    var head_buf: [768]u8 = undefined;
    const head = std.fmt.bufPrint(
        &head_buf,
        "HTTP/1.1 {d} {s}\r\n" ++
            "{s}" ++
            "Content-Type: {s}\r\n" ++
            "Content-Length: {d}\r\n" ++
            "Connection: {s}\r\n" ++
            "{s}" ++
            "\r\n",
        .{ status, reason, g_server_line, content_type, body.len, conn_line, extra_headers },
    ) catch {
        sendStatus(loop, conn, 500, "Internal Server Error");
        return;
    };

    const total_len = head.len + body.len;
    const heap = conn.allocator.alloc(u8, total_len) catch {
        sendStatus(loop, conn, 503, "Service Unavailable");
        return;
    };
    @memcpy(heap[0..head.len], head);
    @memcpy(heap[head.len..], body);

    if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
    conn.write_buf = heap;
    conn.write_pos = 0;
    conn.state = .writing;
    conn.keep_alive = ka;
    conn.response_status = status;
    conn.armTimer(g_timeouts.write_secs);

    loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    doWrite(loop, conn);
}

/// Cheap liveness/readiness probe. Always 200, body "ok\n". The user app
/// never sees the request — k8s `httpGet` probes that fire every few
/// seconds don't serialise through Python at all.
fn serveHealth(loop: *eventloop.Loop, conn: *Connection) void {
    serveFixedBody(loop, conn, 200, "OK", "text/plain; charset=utf-8", "ok\n", "");
}

/// Browsers fetch `/favicon.ico` on first page load. Without this
/// intercept, every hit serialises through Python's routing for a 404
/// (or, worse, a multi-millisecond FastAPI 404 page). 204 + empty body
/// + a 24h `Cache-Control: max-age` so the browser doesn't keep asking.
fn serveFavicon(loop: *eventloop.Loop, conn: *Connection) void {
    serveFixedBody(
        loop, conn, 204, "No Content", "image/x-icon", "",
        "Cache-Control: public, max-age=86400\r\n",
    );
}

/// v1.4: serve a file via `sendfile(2)`. Opens the file, fstat's
/// for size, writes the response head (status line + caller-supplied
/// headers + `Content-Length: <size>` + `Connection: ...`), then
/// hands off to a streaming sendfile loop that runs in `doWriteSendfile`.
/// Falls back to a 500 on any open()/fstat() error. TLS connections
/// can't use sendfile (the kernel writes plaintext), so we 500
/// gracefully there too.
fn serveSendfile(loop: *eventloop.Loop, conn: *Connection, sf: bridge.SendfileRequest) void {
    if (conn.ssl != null and !g_ktls_enabled) {
        // sendfile + userspace TLS don't compose. With kTLS the kernel
        // applies TLS records on the socket so the regular sendfile(2)
        // syscall just works — see `--ktls`. Without kTLS the app
        // should fall back to chunked body for HTTPS endpoints.
        return sendStatus(loop, conn, 500, "Internal Server Error");
    }
    // kTLS path: we still need to flush any plaintext OpenSSL has
    // buffered (handshake state). On a fresh connection right after
    // the handshake, OpenSSL has already pushed cipher state into
    // the kernel — the socket fd is now a kTLS socket, so sendfile
    // emits TLS records directly. We write the head via SSL_write
    // so OpenSSL's bookkeeping stays consistent, then sendfile() the
    // body via the bare fd (kernel encrypts on the way out).

    var path_buf: [4096]u8 = undefined;
    if (sf.path.len >= path_buf.len) {
        return sendStatus(loop, conn, 500, "Internal Server Error");
    }
    @memcpy(path_buf[0..sf.path.len], sf.path);
    path_buf[sf.path.len] = 0;
    const fd = c.open(@as([*c]const u8, @ptrCast(&path_buf[0])), c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) {
        return sendStatus(loop, conn, 404, "Not Found");
    }
    // `struct stat` is opaque under translate-c on musllinux (musl
    // splits it across bits/types files). `lseek(SEEK_END)` returns
    // the same size info without touching the struct, works on both
    // libcs identically. SEEK_SET back so subsequent sendfile starts
    // at offset 0 — actually we pass `&offset` to sendfile and start
    // from 0 explicitly below, so the lseek is just a getter here.
    const size_off = c.lseek(fd, 0, c.SEEK_END);
    if (size_off < 0) {
        _ = c.close(fd);
        return sendStatus(loop, conn, 500, "Internal Server Error");
    }
    const size: u64 = @intCast(size_off);

    const reason: []const u8 = switch (sf.status) {
        200 => "OK",
        206 => "Partial Content",
        else => "OK",
    };
    const conn_line: []const u8 = if (sf.keep_alive) "keep-alive" else "close";

    var head_buf: [1024]u8 = undefined;
    const head = std.fmt.bufPrint(
        &head_buf,
        "HTTP/1.1 {d} {s}\r\n" ++
            "{s}" ++
            "{s}" ++
            "Content-Length: {d}\r\n" ++
            "Connection: {s}\r\n" ++
            "\r\n",
        .{ sf.status, reason, g_server_line, sf.headers_block, size, conn_line },
    ) catch {
        _ = c.close(fd);
        return sendStatus(loop, conn, 500, "Internal Server Error");
    };

    // Write head synchronously (small + fits MTU). For huge headers
    // we'd need to buffer + epoll, but headers always fit < 1 KiB.
    var written: usize = 0;
    while (written < head.len) {
        const r = c.write(conn.fd, @ptrCast(head[written..].ptr), head.len - written);
        if (r < 0) {
            // EINTR: retry, no progress lost. Anything else: drop.
            if (std.posix.errno(r) == .INTR) continue;
            _ = c.close(fd);
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        if (r == 0) {
            _ = c.close(fd);
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        written += @intCast(r);
    }

    // RFC 7230 §3.3.3: HEAD response has the same headers as GET but
    // MUST NOT include a body. Skip the sendfile loop entirely —
    // emitting the body bytes after the head would corrupt the
    // pipeline on keep-alive (the client would parse them as the
    // start of the next response).
    const is_head = std.mem.eql(u8, conn.parsed.?.method(), "HEAD");
    if (is_head) {
        _ = c.close(fd);
        conn.bytes_sent = 0;
        conn.response_status = sf.status;
        conn.keep_alive = sf.keep_alive;
        finishRequest(conn);
        if (sf.keep_alive) {
            keepAliveReset(loop, conn);
        } else {
            loop.remove(conn.fd);
            conn.destroy();
        }
        return;
    }

    // sendfile in a loop until the whole file is on the wire. For
    // very large files this should yield to the event loop; for v1.4
    // we keep it synchronous (the loop handles other connections in
    // between when the socket buffer back-pressures). Future v1.4.x
    // could split into a state-machine sendfile to share the I/O loop.
    var offset: c.off_t = 0;
    var remaining: usize = @intCast(size);
    while (remaining > 0) {
        const sent = sendFileChunk(conn.fd, fd, offset, remaining);
        if (sent < 0) {
            const err = std.posix.errno(sent);
            // EINTR: a signal hit between syscall entry and any data
            // transfer. Retry transparently — no progress to lose.
            // SIGCHLD / SIGUSR1 / a wheel timer firing all land here
            // and would otherwise drop the connection.
            if (err == .INTR) continue;
            // EAGAIN/EWOULDBLOCK on full socket buffer — yield.
            if (err == .AGAIN) {
                // Wait for the socket to be writable. We register
                // the fd for EPOLLOUT and re-enter sendfile on the
                // next event. Simpler v1.4 impl: block here briefly
                // since most files complete in 1-2 syscalls.
                _ = c.close(fd);
                loop.remove(conn.fd);
                conn.destroy();
                return;
            }
            _ = c.close(fd);
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        if (sent == 0) break;
        // v1.12: the cursor is ours on both platforms. Linux's sendfile
        // advances the pointer it was given, but we hand it a scratch copy
        // (see sendFileChunk), and Darwin only honours the offset on the
        // first call of a stream — so advancing here is what keeps the two
        // behaving identically across loop iterations.
        offset += @intCast(sent);
        remaining -= @intCast(sent);
    }
    _ = c.close(fd);

    _ = g_total_bytes_sent.fetchAdd(size, .seq_cst);
    conn.bytes_sent = size;
    conn.response_status = sf.status;
    conn.keep_alive = sf.keep_alive;
    finishRequest(conn);
    if (sf.keep_alive) {
        keepAliveReset(loop, conn);
    } else {
        loop.remove(conn.fd);
        conn.destroy();
    }
}

/// Serve a tracemalloc dump (top-N Python allocations grouped by
/// `lineno`). Allocates a body via the bridge, copies into a heap
/// response, and sends. Body is ~few KiB for typical N=30. The user
/// app never sees this path.
fn serveTracemalloc(loop: *eventloop.Loop, conn: *Connection) void {
    const body = bridge.tracemallocDump(conn.allocator);
    // v1.12 (macOS): serveFixedBody can destroy conn synchronously via
    // doWrite (Connection: close path) — capture the allocator so the
    // defer below is not use-after-free.
    const alloc = conn.allocator;
    defer if (body.len > 0) alloc.free(body);
    const safe_body: []const u8 = if (body.len > 0) body else "tracemalloc not available\n";
    serveFixedBody(loop, conn, 200, "OK", "text/plain; charset=utf-8", safe_body, "");
}

/// v1.5 dispatch introspection. Renders the same fields as the
/// SIGUSR1 stats dump as a single-line JSON document. Bypasses
/// Python entirely (no GIL acquired) so even a deadlocked dispatcher
/// answers the probe.
fn serveDispatch(loop: *eventloop.Loop, conn: *Connection) void {
    // Optional Bearer-token gate. When `dispatch_token` is set, any
    // request without `Authorization: Bearer <token>` matching gets a
    // 401. Constant-time compare avoids leaking length info; the token
    // is short so the cost is trivial.
    if (g_obs.dispatch_token) |expected| {
        const auth = conn.parsed.?.header("authorization") orelse {
            return sendStatus(loop, conn, 401, "Unauthorized");
        };
        const prefix = "Bearer ";
        if (!std.ascii.startsWithIgnoreCase(auth, prefix)) {
            return sendStatus(loop, conn, 401, "Unauthorized");
        }
        const presented = std.mem.trim(u8, auth[prefix.len..], " \t");
        if (presented.len != expected.len) {
            return sendStatus(loop, conn, 401, "Unauthorized");
        }
        var diff: u8 = 0;
        for (presented, expected) |a, b| diff |= a ^ b;
        if (diff != 0) {
            return sendStatus(loop, conn, 401, "Unauthorized");
        }
    }
    var body_buf: [768]u8 = undefined;
    const open_conns = g_active_conns.load(.seq_cst);
    const in_flight = g_in_flight.load(.seq_cst);
    const total_reqs = g_total_requests.load(.seq_cst);
    const total_4xx = g_total_4xx.load(.seq_cst);
    const total_5xx = g_total_5xx.load(.seq_cst);
    const total_bytes_sent = g_total_bytes_sent.load(.seq_cst);
    const total_bytes_recv = g_total_bytes_received.load(.seq_cst);
    const draining: u32 = if (g_draining.load(.seq_cst)) 1 else 0;
    const rss_bytes: u64 = readVmRssBytes();
    const body = std.fmt.bufPrint(
        &body_buf,
        "{{\"open_conns\":{d},\"in_flight\":{d}," ++
            "\"requests_total\":{d},\"responses_4xx\":{d},\"responses_5xx\":{d}," ++
            "\"bytes_sent\":{d},\"bytes_received\":{d}," ++
            "\"rl_table_size\":{d}," ++
            "\"draining\":{d},\"rss_bytes\":{d}}}\n",
        .{
            open_conns,    in_flight, total_reqs, total_4xx, total_5xx,
            total_bytes_sent, total_bytes_recv,
            g_rl_count,
            draining, rss_bytes,
        },
    ) catch {
        sendStatus(loop, conn, 500, "Internal Server Error");
        return;
    };
    serveFixedBody(loop, conn, 200, "OK", "application/json; charset=utf-8", body, "");
}

/// v1.6 graceful-drain endpoint. POST/PUT flips `g_draining` to true;
/// the main loop notices on the next iteration and behaves identically
/// to a SIGTERM-driven drain (stops accepting, lets in-flight finish,
/// exits when shutdown_timeout elapses or all conns close). GET is an
/// idempotent probe — returns the current state without flipping.
/// Other verbs return 405 so a curl typo doesn't accidentally drain.
fn serveDrainEndpoint(loop: *eventloop.Loop, conn: *Connection) void {
    const req = conn.parsed.?;
    if (std.mem.eql(u8, req.method(), "POST") or std.mem.eql(u8, req.method(), "PUT")) {
        const was_draining = g_draining.swap(true, .seq_cst);
        const body = if (was_draining)
            "{\"draining\":true,\"changed\":false}\n"
        else
            "{\"draining\":true,\"changed\":true}\n";
        return serveFixedBody(loop, conn, 200, "OK", "application/json; charset=utf-8", body, "");
    }
    if (std.mem.eql(u8, req.method(), "GET") or std.mem.eql(u8, req.method(), "HEAD")) {
        const draining = g_draining.load(.seq_cst);
        const body = if (draining)
            "{\"draining\":true}\n"
        else
            "{\"draining\":false}\n";
        return serveFixedBody(loop, conn, 200, "OK", "application/json; charset=utf-8", body, "");
    }
    serveFixedBody(loop, conn, 405, "Method Not Allowed", "text/plain; charset=utf-8", "method not allowed\n", "Allow: GET, HEAD, POST, PUT\r\n");
}

/// CORS preflight intercept. Answers OPTIONS-with-Origin from Zig with a
/// permissive policy (`*` origins, common methods + headers, 24h cache).
/// The user app never sees preflight requests — useful for SPA workloads
/// where every cross-origin route triggers one. Strictly stricter
/// allowlists must still be done in the app (we don't read its CORS
/// config).
fn serveCorsPreflight(loop: *eventloop.Loop, conn: *Connection) void {
    const cors_headers =
        "Access-Control-Allow-Origin: *\r\n" ++
        "Access-Control-Allow-Methods: GET, POST, PUT, PATCH, DELETE, OPTIONS\r\n" ++
        "Access-Control-Allow-Headers: Content-Type, Authorization, X-Requested-With\r\n" ++
        "Access-Control-Max-Age: 86400\r\n";
    serveFixedBody(loop, conn, 204, "No Content", "text/plain; charset=utf-8", "", cors_headers);
}

fn linkStalled(conn: *Connection) void {
    if (conn.stalled) return;
    conn.stalled = true;
    conn.stalled_prev = null;
    conn.stalled_next = conn.runtime.stalled_head;
    if (conn.runtime.stalled_head) |h| h.stalled_prev = conn;
    conn.runtime.stalled_head = conn;
}

fn unlinkStalled(conn: *Connection) void {
    if (!conn.stalled) return;
    if (conn.stalled_prev) |p| {
        p.stalled_next = conn.stalled_next;
    } else {
        conn.runtime.stalled_head = conn.stalled_next;
    }
    if (conn.stalled_next) |n| n.stalled_prev = conn.stalled_prev;
    conn.stalled = false;
    conn.stalled_next = null;
    conn.stalled_prev = null;
}

fn linkH2Ws(conn: *Connection) void {
    if (conn.h2_ws_counted) return;
    conn.h2_ws_counted = true;
    conn.h2_ws_next = conn.runtime.h2_ws_head;
    conn.runtime.h2_ws_head = conn;
    _ = g_ws_conns.fetchAdd(1, .seq_cst);
}

fn unlinkH2Ws(conn: *Connection) void {
    if (!conn.h2_ws_counted) return;
    conn.h2_ws_counted = false;
    if (conn.runtime.h2_ws_head == conn) {
        conn.runtime.h2_ws_head = conn.h2_ws_next;
    } else {
        var prev = conn.runtime.h2_ws_head;
        while (prev) |p| {
            if (p.h2_ws_next == conn) {
                p.h2_ws_next = conn.h2_ws_next;
                break;
            }
            prev = p.h2_ws_next;
        }
    }
    conn.h2_ws_next = null;
    _ = g_ws_conns.fetchSub(1, .seq_cst);
}

// Sentinel pointer used as `event.data.ptr` for the listening socket so the
// event loop can tell it apart from connection events without a hashmap.
var listener_marker: u8 = 0;

fn isListenerEvent(data: ?*anyopaque) bool {
    return data == @as(*anyopaque, @ptrCast(&listener_marker));
}

fn onSignal(_: c_int) callconv(.c) void {
    // First signal: enter graceful-drain mode (stop accepting, let
    // in-flight finish). Second signal (or the shutdown deadline elapsing):
    // force immediate exit.
    if (g_draining.swap(true, .seq_cst)) {
        g_should_stop.store(true, .seq_cst);
    }
    // Wake the I/O loop. SHUT_RD on the listener returns EAGAIN-ish on the
    // next accept and triggers an EPOLLIN/EPOLLERR event so `loop.wait`
    // returns; main loop then sees `g_draining` and acts.
    const fd = g_listen_fd.load(.seq_cst);
    if (fd >= 0) {
        _ = c.shutdown(fd, c.SHUT_RD);
    }
}

fn ignoreSignal(_: c_int) callconv(.c) void {}

fn onUsr1(_: c_int) callconv(.c) void {
    g_dump_stats.store(true, .seq_cst);
}

fn installSignalHandlers() void {
    // Translate-c rejects SIG_ERR / SIG_IGN sentinel values; see memory note.
    _ = c.signal(c.SIGINT, &onSignal);
    _ = c.signal(c.SIGTERM, &onSignal);
    _ = c.signal(c.SIGPIPE, &ignoreSignal);
    _ = c.signal(c.SIGUSR1, &onUsr1);
    _ = c.signal(c.SIGHUP, &onHup);
}

/// SIGHUP → main loop will re-parse `runtime_config_path`.
var g_runtime_reload_pending: std.atomic.Value(bool) =
    std.atomic.Value(bool).init(false);

fn onHup(_: c_int) callconv(.c) void {
    g_runtime_reload_pending.store(true, .seq_cst);
}

/// Parse one `key=value` line and apply to the live limits/obs.
/// Returns true if the key was recognised.
fn applyRuntimeKey(key: []const u8, value: []const u8) bool {
    if (std.mem.eql(u8, key, "rate_limit_per_sec")) {
        const v = std.fmt.parseInt(u32, value, 10) catch return false;
        g_limits.rate_limit_per_sec = v;
        return true;
    }
    if (std.mem.eql(u8, key, "rate_limit_burst")) {
        const v = std.fmt.parseInt(u32, value, 10) catch return false;
        g_limits.rate_limit_burst = v;
        return true;
    }
    if (std.mem.eql(u8, key, "max_connections_per_ip")) {
        const v = std.fmt.parseInt(u32, value, 10) catch return false;
        g_limits.max_connections_per_ip = v;
        return true;
    }
    if (std.mem.eql(u8, key, "max_connection_lifetime_secs")) {
        const v = std.fmt.parseInt(u32, value, 10) catch return false;
        g_limits.max_connection_lifetime_secs = v;
        return true;
    }
    if (std.mem.eql(u8, key, "access_log")) {
        g_obs.access_log = std.mem.eql(u8, value, "true") or
            std.mem.eql(u8, value, "1") or
            std.mem.eql(u8, value, "yes");
        return true;
    }
    return false;
}

/// Re-read `runtime_config_path` and apply any recognised keys. Runs
/// only on the I/O loop thread (after observing `g_runtime_reload_pending`)
/// so direct writes to `g_limits` / `g_obs` are safe — workers read these
/// fields via plain loads on the same thread on every request.
fn reloadRuntimeConfig() void {
    const path_z = if (g_obs.runtime_config_path) |p| p else return;
    var path_buf: [4096]u8 = undefined;
    if (path_z.len >= path_buf.len) return;
    @memcpy(path_buf[0..path_z.len], path_z);
    path_buf[path_z.len] = 0;
    const fd = c.open(@as([*c]const u8, @ptrCast(&path_buf[0])), c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) {
        var err_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&err_buf, "saltare: SIGHUP: cannot open {s}\n", .{path_z}) catch return;
        _ = c.write(2, msg.ptr, msg.len);
        return;
    }
    defer _ = c.close(fd);
    var buf: [4096]u8 = undefined;
    const n = c.read(fd, &buf, buf.len);
    if (n <= 0) return;
    const text = buf[0..@intCast(n)];
    var applied: u32 = 0;
    var unknown: u32 = 0;
    var iter = std.mem.splitScalar(u8, text, '\n');
    while (iter.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (applyRuntimeKey(key, value)) {
            applied += 1;
        } else {
            unknown += 1;
        }
    }
    var msg_buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &msg_buf,
        "saltare: SIGHUP: applied {d} key(s), {d} unknown\n",
        .{ applied, unknown },
    ) catch return;
    _ = c.write(2, msg.ptr, msg.len);
}

/// Emit a one-line JSON snapshot of saltare's runtime state on stderr.
/// Triggered by `SIGUSR1`; never throws (best-effort `write(2)`).
/// Format: `{"event":"saltare.stats","open_conns":N,"in_flight":M,...}`.
fn dumpStats() void {
    const open_conns = g_active_conns.load(.seq_cst);
    const in_flight = g_in_flight.load(.seq_cst);
    const total_reqs = g_total_requests.load(.seq_cst);
    const rss_kib: u64 = readVmRssBytes() / 1024;
    const draining = g_draining.load(.seq_cst);
    var buf: [512]u8 = undefined;
    const out = std.fmt.bufPrint(
        &buf,
        "{{\"event\":\"saltare.stats\",\"open_conns\":{d},\"in_flight\":{d}," ++
            "\"requests_total\":{d},\"rss_kib\":{d},\"rl_table_size\":{d}," ++
            "\"draining\":{}}}\n",
        .{ open_conns, in_flight, total_reqs, rss_kib, g_rl_count, draining },
    ) catch return;
    _ = c.write(2, out.ptr, out.len);
}

fn parseIpv4(host: []const u8, port: u16) !c.struct_sockaddr_in {
    var bytes: [4]u8 = undefined;
    var idx: usize = 0;
    var iter = std.mem.splitScalar(u8, host, '.');
    while (iter.next()) |octet| {
        if (idx >= 4) return error.InvalidAddress;
        bytes[idx] = std.fmt.parseInt(u8, octet, 10) catch return error.InvalidAddress;
        idx += 1;
    }
    if (idx != 4) return error.InvalidAddress;

    var addr: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
    addr.sin_family = @intCast(c.AF_INET);
    addr.sin_port = std.mem.nativeToBig(u16, port);
    addr.sin_addr.s_addr = @bitCast(bytes);
    return addr;
}

/// Detect IPv6 by presence of any colon. Bracketed notation (`[::1]`) is
/// also accepted and stripped — common in Docker / reverse-proxy configs.
inline fn isIpv6(host: []const u8) bool {
    return std.mem.indexOfScalar(u8, host, ':') != null;
}

/// Parse a textual IPv6 address into a `sockaddr_in6`. Uses libc's
/// `inet_pton(AF_INET6, ...)` so we get the full RFC 5952 grammar (`::`,
/// IPv4-mapped, etc.) without reinventing it. Brackets are stripped if
/// present.
fn parseIpv6(host: []const u8, port: u16) !c.struct_sockaddr_in6 {
    var stripped = host;
    if (stripped.len >= 2 and stripped[0] == '[' and stripped[stripped.len - 1] == ']') {
        stripped = stripped[1 .. stripped.len - 1];
    }

    // inet_pton wants a NUL-terminated string. Stack-buffer it; v6
    // textual form is bounded at 45 chars + NUL (with a dotted-quad
    // suffix), so a 64-byte buffer is more than enough.
    var nul_buf: [64]u8 = undefined;
    if (stripped.len >= nul_buf.len) return error.InvalidAddress;
    @memcpy(nul_buf[0..stripped.len], stripped);
    nul_buf[stripped.len] = 0;

    var addr: c.struct_sockaddr_in6 = std.mem.zeroes(c.struct_sockaddr_in6);
    addr.sin6_family = @intCast(c.AF_INET6);
    addr.sin6_port = std.mem.nativeToBig(u16, port);
    if (c.inet_pton(c.AF_INET6, &nul_buf[0], &addr.sin6_addr) != 1) {
        return error.InvalidAddress;
    }
    return addr;
}

const ConnState = enum {
    /// PROXY-protocol v1 line still being read. Only entered when
    /// `proxy_protocol=True`; transitions to `.handshaking` (TLS) or
    /// `.reading` (plain) once the line is fully parsed.
    proxy_pending,
    /// TLS handshake in progress. Plaintext connections start in `.reading`.
    handshaking,
    reading,
    /// v1.9: HTTP/2 over TLS detected via ALPN, or h2c upgrade accepted.
    /// Active HTTP/2 connection with multiplexed streams.
    http2,
    writing,
    /// v1.12: the request head was rejected before it was fully read
    /// (414 / 431), so the peer may still be writing. Read and throw away
    /// what is left before closing — see `doDiscard`.
    discarding,
};

/// v1.12: cap on bytes discarded by `doDiscard` after a 414/431, and the
/// wall-clock cap on the whole phase. Both are needed: the byte budget
/// bounds a fast flood, the timer bounds a slow trickle that never
/// reaches it. A fixed 4 KiB of stack scratch, so the drain allocates
/// nothing.
const discard_budget: u32 = 64 * 1024;
const discard_secs: u32 = 1;

const Protocol = enum { http, websocket };

/// WebSocket-only state stored in a tagged union alongside the http
/// `void` variant so HTTP connections pay zero bytes for WS fields.
/// 72 B saved per HTTP conn; at 1024 idle connections ~72 KiB. (The
/// figure was documented as ~52 B, which was already stale; measured
/// with @sizeOf. The v1.12 `close_sent` field fit in existing padding
/// and cost nothing.)
const WsState = struct {
    /// Opaque handle returned by Python's `ws_open`.
    handle: c_long = 0,
    /// Opcode of the first frame in a fragmented message.
    frag_opcode: u8 = 0,
    /// rsv1 of the first frame (RFC 7692 per-message-deflate hint).
    frag_rsv1: bool = false,
    /// Heap-allocated reassembly buffer.
    frag_buf: ?[]u8 = null,
    /// Bytes in frag buffer.
    frag_len: usize = 0,
    /// Per-message-deflate negotiated.
    pmd_active: bool = false,
    /// Singly-linked list pointer for the per-serve WS list (Runtime.ws_head).
    list_next: ?*Connection = null,
    /// Cached request-target copy for WS-CLOSE log lines.
    log_path: ?[]u8 = null,
    /// CLOCK_MONOTONIC ns of last inbound WS activity.
    last_activity_ns: i64 = 0,
    /// v1.12: the close code this server sent, if any. `destroy()` hands
    /// it to the app as the `websocket.disconnect` code so a handler can
    /// tell *why* the connection ended — saltare rejects an oversized
    /// message with 1009 (RFC 6455 §7.4.1) and the client sees exactly
    /// that, but the app was told 1006, the same code it gets when the
    /// network dies. Null means "we never sent a close", so peer RST and
    /// teardown still report 1006.
    close_sent: ?u16 = null,
};

/// v1.15: one concurrent HTTP/2 stream. The Python dispatcher keys each
/// stream's `_HttpState` by `handle`, so multiple streams on one connection
/// are just multiple handles; the transcoder serialises each stream's
/// HTTP/1.1-shaped response into its own HEADERS/DATA frames.
const H2Stream = struct {
    id: u31,
    handle: c_long,
    tc: *h2_response.Transcoder,
    active: bool,
    response_status: u16 = 0,
    request_start_ns: i64 = 0,
    request_in_flight: bool = true,
};

/// v1.15: RFC 8441 WebSocket-over-HTTP/2. DATA frame payloads carry
/// RFC 6455 frames; the per-stream buffer reassembles frames that straddle
/// DATA boundaries.
const H2Ws = struct {
    id: u31,
    handle: c_long,
    buf: std.ArrayList(u8),
    pending: std.ArrayList(u8) = .empty,
    send_window: i64 = 65535,
    closed: bool = false,
};

const Connection = struct {
    fd: c_int,
    state: ConnState,

    /// Peer IP (v4-in-v6 mapped) captured at accept time. Used by the
    /// rate limiter. [16]u8 instead of u128 so the struct keeps a
    /// 8-byte alignment (u128 forces 16-byte align, which breaks the
    /// `@fieldParentPtr("timer_node", ...)` upcast in `fireExpired`).
    peer_key: [16]u8,
    /// TCP peer port at accept time, host byte order. Surfaced as the
    /// second tuple element of `scope["client"]` (0 for UDS / PROXY v2).
    peer_port: u16,
    /// True when peer_key is populated. False for UDS connections
    /// (where rate-limiting by peer IP makes no sense) and for the
    /// brief moment between Connection.create and the accept path
    /// stamping the address.
    has_peer_key: bool,
    /// Index into `g_rl_entries` for the per-IP connection counter.
    /// `0xFFFF` (= u16 max) means "no entry" (cap disabled, UDS, or
    /// table evicted). On `Connection.destroy` we decrement by index;
    /// the index is stable as long as we never compact the array, and
    /// we never do.
    rl_entry_idx: u16,

    /// Borrowed from the pool while a request is in flight, returned to the
    /// pool when the connection goes idle (between keep-alive requests).
    /// Null means "no request in progress, no buffer reserved".
    read_buf: ?*pool_mod.Buffer,
    read_total: usize,

    // Filled in once the head is fully parsed. `parsed.headers` slices into
    // the active read_buf's `headers` array; both are owned by the pool
    // buffer and freed together by `releaseBuffer`. `parsed` MUST be
    // cleared before releasing the buffer.
    parsed: ?http.Request,
    body_offset: usize,
    /// For Content-Length requests: the declared body size.
    /// For chunked requests: set after decoding finishes to the decoded length.
    body_len: usize,

    // Chunked-decoder state. Used only when `parsed.?.is_chunked` is true.
    // Both offsets are relative to `body_offset` (i.e., into `data[body_offset..]`).
    chunk_state: http.ChunkState,
    chunk_consumed: usize,
    chunk_decoded: usize,

    // Allocated by bridge.dispatch (or sendStatus); freed in `destroy` or
    // when transitioning back to .reading on keep-alive.
    write_buf: []u8,
    write_pos: usize,

    /// Set by `dispatch` based on the request's Connection header / version.
    /// Drives whether `doWrite` resets for the next request or closes.
    keep_alive: bool,

    allocator: std.mem.Allocator,
    pool: *pool_mod.Pool,

    /// Set when accept() handed us a TLS-bound fd. Null for plaintext.
    ssl: ?*tls.Ssl,

    /// Tagged union: `.http` (void) or `.websocket` (WsState).
    /// HTTP connections pay zero RAM for WS state (72 B saved per HTTP
    /// conn). The tag doubles as the protocol discriminator.
    data: union(Protocol) {
        http: void,
        websocket: WsState,
    } = .{ .http = {} },

    /// Embedded directly so arming / cancelling is allocation-free. The
    /// wheel manages an intrusive doubly-linked list through this field.
    timer_node: timer.Node,
    /// Pointer to the run()-local wheel, so destroy() can cancel the timer
    /// without needing the wheel passed through every call site.
    wheel: *timer.Wheel,
    /// v1.11 — pointer to the per-serve `Runtime` (stalled/WS lists). Lets
    /// `destroy()` and the link/unlink helpers reach the lists without a
    /// `loop` param, and keeps that state per-interpreter rather than global.
    runtime: *Runtime,

    /// v1.12: bytes `doDiscard` may still throw away. Zero outside the
    /// `.discarding` state, so the drain costs one already-padded word per
    /// connection and nothing at all per request.
    discard_left: u32 = 0,

    /// Opaque handle into Python's `_dispatcher.http_states` for the
    /// in-flight request. Zero between requests.
    dispatch_handle: c_long,
    /// True while the asyncio Task driving the request is alive. Cleared
    /// when the Task completes or the connection is torn down.
    dispatch_active: bool,
    /// Linked-list pointers for the global "stalled" list of connections
    /// whose Task is parked waiting on something that's not socket I/O
    /// (typically: still chaining through framework setup awaits). The
    /// main loop walks this list after each `loop.wait` and runs one
    /// global asyncio pump to advance every stalled Task in lockstep.
    stalled_next: ?*Connection,
    stalled_prev: ?*Connection,
    stalled: bool,

    /// Number of HTTP requests fully served on this connection so far.
    /// Compared against `g_limits.max_keepalive_requests` at the start of
    /// each new request; once the cap is hit, `keep_alive` is forced false
    /// to recycle the connection.
    keepalive_request_count: u32,

    // Per-request metrics state. Reset at dispatch start, read by the
    // access-log emit path right before keepAliveReset / close. None of
    // these cost a syscall when access_log is off.
    /// HTTP status code of the in-flight or just-finished response. 0
    /// before we've parsed any wire bytes for this request.
    response_status: u16,
    /// Bytes successfully written to the socket for this request, summed
    /// across all chunks of a streamed response.
    bytes_sent: u64,
    /// CLOCK_MONOTONIC nanoseconds at request start (after parse-success);
    /// used to compute latency for the access log. 0 when access_log off.
    request_start_ns: i64,
    /// True when the dispatch path incremented `g_in_flight` for this
    /// request and `finishRequest` therefore needs to symmetrically
    /// decrement it. False on early sendStatus paths (parse errors).
    request_in_flight: bool,

    /// CLOCK_MONOTONIC ns at accept time. Used by `max_connection_lifetime_secs`
    /// to force-close connections past their wall-clock budget — protects
    /// against per-conn state accumulation in long-lived clients beyond
    /// what `max_keepalive_requests` (request-count based) catches.
    accepted_ns: i64,

    // v1.4: request-body streaming state. When the declared
    // `Content-Length` exceeds the read buffer's available space,
    // `dispatch()` fires immediately with the body bytes already
    // received plus `more_body=True`, then leaves the connection
    // in `.body_streaming` so subsequent reads push more chunks
    // into the running ASGI task via `bridge.httpDispatchPushBody`.
    // `body_streaming_consumed` tracks bytes already pushed so we
    // know when to send the final `more_body=False`.
    body_streaming: bool,
    body_streaming_consumed: usize,

    // v1.9: HTTP/2 connection state. Null for HTTP/1.1 connections.
    // Allocated only when HTTP/2 is negotiated (TLS ALPN or h2c upgrade).
    h2_conn: ?*h2.Connection,
    /// v1.9: pending HTTP/2 upgrade state. Set when a plaintext connection
    /// sends an upgrade request; cleared once the preface is processed.
    h2_upgrade_pending: bool,
    /// v1.11: per-stream HTTP/1.1→HTTP/2 response transcoder. Created when a
    /// stream's dispatch starts, freed in finishRequest when its response
    /// completes (so the next stream on this connection gets a fresh one).
    /// Null for HTTP/1.1 connections and between H2 streams.
    h2_resp: ?*h2_response.Transcoder,
    /// v1.15: concurrent HTTP/2 streams keyed by stream id. Null until the
    /// first HEADERS frame (so HTTP/1.1 connections pay one pointer).
    h2_streams: ?*std.AutoHashMap(u31, *H2Stream),
    /// v1.15: RFC 8441 WebSocket-over-HTTP/2 streams.
    h2_ws_streams: ?*std.AutoHashMap(u31, *H2Ws),
    /// v1.15: intrusive node for Runtime.h2_ws_head.
    h2_ws_next: ?*Connection,
    h2_ws_counted: bool,

    fn create(
        allocator: std.mem.Allocator,
        pool: *pool_mod.Pool,
        fd: c_int,
        wheel: *timer.Wheel,
        rt: *Runtime,
    ) !*Connection {
        const conn = try allocator.create(Connection);
        conn.* = .{
            .fd = fd,
            .state = .reading,
            .peer_key = std.mem.zeroes([16]u8),
            .peer_port = 0,
            .has_peer_key = false,
            .rl_entry_idx = 0xFFFF,
            .read_buf = null,
            .read_total = 0,
            .parsed = null,
            .body_offset = 0,
            .body_len = 0,
            .chunk_state = http.ChunkState.init(),
            .chunk_consumed = 0,
            .chunk_decoded = 0,
            .write_buf = &.{},
            .write_pos = 0,
            .keep_alive = false,
            .allocator = allocator,
            .pool = pool,
            .ssl = null,
            .data = .{ .http = {} },
            .timer_node = .{ .next = null, .prev = null, .bucket = 0, .armed = false },
            .wheel = wheel,
            .runtime = rt,
            .dispatch_handle = 0,
            .dispatch_active = false,
            .stalled_next = null,
            .stalled_prev = null,
            .stalled = false,
            .keepalive_request_count = 0,
            .response_status = 0,
            .bytes_sent = 0,
            .request_start_ns = 0,
            .request_in_flight = false,
            .accepted_ns = monoNs(),
            .body_streaming = false,
            .body_streaming_consumed = 0,
            .h2_conn = null,
            .h2_upgrade_pending = false,
            .h2_resp = null,
            .h2_streams = null,
            .h2_ws_streams = null,
            .h2_ws_next = null,
            .h2_ws_counted = false,
        };
        return conn;
    }

    fn destroy(self: *Connection) void {
        // v1.7.1: centralise WebSocket teardown here so every path that
        // calls `destroy()` (timer expiry, peer RST mid-write, server
        // shutdown drain, etc.) emits a WS-CLOSE log line, tells Python
        // to cancel the consumer task, and unlinks from the WS list.
        // Was: `doWrite`'s `.closed/.fatal` arm called destroy directly,
        // leaving the Python-side `_WsState` + asyncio Task pinned in
        // memory forever and the log file with a WS-CONNECT but no
        // matching WS-CLOSE — a real leak under churn.
        if (self.data == .websocket) {
            // 1. Access-log line. `wsTeardown` (when it's the caller)
            //    has already emitted this — destroy() is now also a
            //    legal entry point so we emit here too. Duplicate
            //    lines on the wsTeardown path are avoided by clearing
            //    `protocol` after the log; see below.
            emitWsAccessLog(self, "WS-CLOSE", 1006, self.bytes_sent);
            // 2. Notify Python so the consumer task is cancelled and
            //    `_WsState` released. Without this the Task is parked
            //    on `receive_queue.get()` forever; the test_ws_stress
            //    case that simulated 40 dropped connections previously
            //    leaked ~5 KiB Python heap each.
            if (self.data.websocket.handle != 0) {
                const final = bridge.wsDisconnect(
                    self.data.websocket.handle,
                    self.data.websocket.close_sent orelse 1006,
                    self.allocator,
                );
                if (final.len > 0) self.allocator.free(final);
                self.data.websocket.handle = 0;
            }
            // Free frag buffer before transitioning the union.
            if (self.data.websocket.frag_buf) |b| self.allocator.free(b);
            // 3. Decrement live-WS counter + unlink from the WS list.
            _ = g_ws_conns.fetchSub(1, .seq_cst);
            if (self.runtime.ws_head == self) {
                self.runtime.ws_head = self.data.websocket.list_next;
            } else {
                var prev = self.runtime.ws_head;
                while (prev) |p| {
                    if (p.data.websocket.list_next == self) {
                        p.data.websocket.list_next = self.data.websocket.list_next;
                        break;
                    }
                    prev = p.data.websocket.list_next;
                }
            }
            self.data.websocket.list_next = null;
            // Release the cached log path AFTER the WS-CLOSE line
            // above has read it.
            if (self.data.websocket.log_path) |p| {
                self.allocator.free(p);
                self.data.websocket.log_path = null;
            }
            // Clear the protocol so a defensive re-entry (e.g. the
            // wsTeardown→destroy chain we still keep for the explicit
            // close path) doesn't double-log / double-disconnect.
            self.data = .{ .http = {} };
        }
        self.wheel.cancel(&self.timer_node);
        unlinkStalled(self);
        if (self.dispatch_active and self.dispatch_handle != 0) {
            // Re-acquires the GIL; cancels the asyncio Task and frees the
            // per-request state on the Python side.
            bridge.httpDispatchAbort(self.dispatch_handle);
            self.dispatch_active = false;
            self.dispatch_handle = 0;
        }
        // v1.9: HTTP/2 connection state cleanup.
        if (self.h2_conn) |hc| {
            hc.deinit();
            self.allocator.destroy(hc);
            self.h2_conn = null;
        }
        // v1.11: per-stream HTTP/2 response transcoder.
        if (self.h2_resp) |tc| {
            tc.deinit();
            self.allocator.destroy(tc);
            self.h2_resp = null;
        }
        // v1.15: concurrent HTTP/2 streams. Abort every live dispatch and
        // free its transcoder before the map itself goes away.
        if (self.h2_streams) |map| {
            var it = map.valueIterator();
            while (it.next()) |st_ptr| {
                const st = st_ptr.*;
                if (st.active) _ = bridge.httpDispatchAbort(st.handle);
                st.tc.deinit();
                self.allocator.destroy(st.tc);
                self.allocator.destroy(st);
            }
            map.deinit();
            self.allocator.destroy(map);
            self.h2_streams = null;
        }
        if (self.h2_ws_streams) |map| {
            var it = map.valueIterator();
            while (it.next()) |ws_ptr| {
                const ws_stream = ws_ptr.*;
                const final = bridge.wsDisconnect(ws_stream.handle, 1001, self.allocator);
                if (final.len > 0) self.allocator.free(final);
                ws_stream.buf.deinit(self.allocator);
                ws_stream.pending.deinit(self.allocator);
                self.allocator.destroy(ws_stream);
            }
            map.deinit();
            self.allocator.destroy(map);
            self.h2_ws_streams = null;
            unlinkH2Ws(self);
        }
        if (self.ssl) |s| tls.freeSsl(s);
        if (self.read_buf) |b| self.pool.release(b, monoNs());
        if (self.write_buf.len > 0) self.allocator.free(self.write_buf);
        _ = c.close(self.fd);
        // Pair the per-IP connection counter inc'd at accept (no-op
        // when the cap was disabled or the peer is UDS).
        perIpConnRelease(self.rl_entry_idx);
        // Pair with the increment in acceptAll. Subtract before destroying
        // so `g_active_conns` reflects the soon-to-be-freed slot.
        _ = g_active_conns.fetchSub(1, .seq_cst);
        self.allocator.destroy(self);
    }

    inline fn armTimer(self: *Connection, seconds: u32) void {
        self.wheel.arm(&self.timer_node, seconds);
    }

    inline fn cancelTimer(self: *Connection) void {
        self.wheel.cancel(&self.timer_node);
    }

    fn ensureBuffer(self: *Connection) !void {
        if (self.read_buf == null) {
            self.read_buf = try self.pool.acquire();
        }
    }

    fn releaseBuffer(self: *Connection) void {
        if (self.read_buf) |b| {
            self.pool.release(b, monoNs());
            self.read_buf = null;
        }
    }

    /// Swap the connection's small buffer for a large one, copying the
    /// in-flight read bytes across. Called from `doReadHttp` when a small
    /// buffer fills before the headers fit, and from `dispatch()` when
    /// `body_offset + body_len` would overflow the small data block but
    /// fits in the large one. The caller must not have called `parse()`
    /// successfully yet — `parsed.headers` would otherwise dangle (the
    /// headers array lives inside the buffer struct).
    fn upgradeBuffer(self: *Connection) !void {
        const old = self.read_buf orelse return;
        if (old.data.len == pool_mod.LARGE_DATA_SIZE) return; // already large
        const large = try self.pool.acquireLarge();
        @memcpy(large.data[0..self.read_total], old.data[0..self.read_total]);
        self.pool.release(old, monoNs());
        self.read_buf = large;
    }
};

/// Detect systemd socket activation per the `sd_listen_fds(3)`
/// protocol. Returns `fd 3` (the first inherited socket) when:
///   1. `LISTEN_PID` env equals our pid (so we don't pick up a fd
///      meant for a parent that re-execed us);
///   2. `LISTEN_FDS` is set to a positive number (we use the first).
/// On match, the env vars are cleared so children we fork later don't
/// inherit them and re-resolve the same fd. Returns null when not
/// running under systemd socket activation.
fn detectSystemdSocket() ?c_int {
    const pid_z = std.c.getenv("LISTEN_PID") orelse return null;
    const fds_z = std.c.getenv("LISTEN_FDS") orelse return null;
    const pid_str = std.mem.span(@as([*:0]const u8, @ptrCast(pid_z)));
    const fds_str = std.mem.span(@as([*:0]const u8, @ptrCast(fds_z)));
    const expected_pid = std.fmt.parseInt(c.pid_t, pid_str, 10) catch return null;
    if (expected_pid != c.getpid()) return null;
    const n_fds = std.fmt.parseInt(c_int, fds_str, 10) catch return null;
    if (n_fds < 1) return null;
    // sd_listen_fds reserves fds [3, 3 + n_fds). We accept the first.
    const fd: c_int = 3;
    // Best-effort: clear so forked workers don't re-detect.
    _ = unsetenvC("LISTEN_PID");
    _ = unsetenvC("LISTEN_FDS");
    _ = unsetenvC("LISTEN_FDNAMES");
    return fd;
}

extern fn unsetenv(name: [*:0]const u8) c_int;
inline fn unsetenvC(name: [*:0]const u8) c_int {
    return unsetenv(name);
}

/// Public wrapper used by the multi-worker master to bind the listen
/// socket once before forking. Workers later receive this fd via
/// `run(..., inherited_listen_fd=fd)`.
pub fn bindAndListen(host: []const u8, port: u16, uds_path: ?[]const u8, reuse_port: bool) !c_int {
    if (uds_path) |p| return bindUnixSocket(p);
    return bindTcpSocket(host, port, reuse_port);
}

fn bindTcpSocket(host: []const u8, port: u16, reuse_port: bool) !c_int {
    if (isIpv6(host)) return bindTcpSocketV6(host, port, reuse_port);

    const addr = try parseIpv4(host, port);
    const fd = socketNonBlock(c.AF_INET, c.SOCK_STREAM, c.IPPROTO_TCP);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);

    var yes: c_int = 1;
    if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, @ptrCast(&yes), @sizeOf(c_int)) != 0) {
        return error.SetsockoptFailed;
    }
    if (reuse_port and c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEPORT, @ptrCast(&yes), @sizeOf(c_int)) != 0) {
        return error.SetsockoptFailed;
    }
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) return error.BindFailed;
    // TCP_FASTOPEN: opt-in. Kernel needs `net.ipv4.tcp_fastopen` set
    // to a value that includes server-side support (3 enables both).
    if (g_limits.tcp_fastopen_qlen > 0) {
        var qlen = g_limits.tcp_fastopen_qlen;
        _ = c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_FASTOPEN, @ptrCast(&qlen), @sizeOf(c_int));
    }
    if (c.listen(fd, g_limits.listen_backlog) != 0) return error.ListenFailed;
    return fd;
}

fn bindTcpSocketV6(host: []const u8, port: u16, reuse_port: bool) !c_int {
    const addr = try parseIpv6(host, port);
    const fd = socketNonBlock(c.AF_INET6, c.SOCK_STREAM, c.IPPROTO_TCP);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);

    var yes: c_int = 1;
    if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEADDR, @ptrCast(&yes), @sizeOf(c_int)) != 0) {
        return error.SetsockoptFailed;
    }
    if (reuse_port and c.setsockopt(fd, c.SOL_SOCKET, c.SO_REUSEPORT, @ptrCast(&yes), @sizeOf(c_int)) != 0) {
        return error.SetsockoptFailed;
    }
    // IPV6_V6ONLY=0 would dual-bind v4/v6 on Linux but the kernel default
    // varies by distro; explicit IPV6_V6ONLY=1 is safer. Users who want
    // v4 traffic can run a second listener.
    if (c.setsockopt(fd, c.IPPROTO_IPV6, c.IPV6_V6ONLY, @ptrCast(&yes), @sizeOf(c_int)) != 0) {
        return error.SetsockoptFailed;
    }
    if (c.bind(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) return error.BindFailed;
    // TCP_FASTOPEN: opt-in. Kernel needs `net.ipv4.tcp_fastopen` set
    // to a value that includes server-side support (3 enables both).
    if (g_limits.tcp_fastopen_qlen > 0) {
        var qlen = g_limits.tcp_fastopen_qlen;
        _ = c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_FASTOPEN, @ptrCast(&qlen), @sizeOf(c_int));
    }
    if (c.listen(fd, g_limits.listen_backlog) != 0) return error.ListenFailed;
    return fd;
}

/// Bind a Unix domain socket at `path` for AF_UNIX accept(). Caller is
/// responsible for unlinking the path on shutdown (run() does this in a
/// defer block). v0.15: server-only; no abstract namespace, no SO_PEERCRED
/// auth. Behind nginx on the same host, this avoids the localhost TCP
/// stack entirely.
fn bindUnixSocket(path: []const u8) !c_int {
    if (path.len == 0 or path.len >= @sizeOf(@TypeOf(@as(c.struct_sockaddr_un, undefined).sun_path))) {
        return error.InvalidAddress;
    }
    const fd = socketNonBlock(c.AF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);

    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    @memcpy(addr.sun_path[0..path.len], path);
    addr.sun_path[path.len] = 0;

    // Best-effort: remove a leftover socket file from a previous run that
    // exited without unlinking. The bind would otherwise fail EADDRINUSE.
    {
        var z: [108]u8 = undefined;
        @memcpy(z[0..path.len], path);
        z[path.len] = 0;
        _ = std.c.unlink(@ptrCast(&z));
    }

    if (c.bind(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) return error.BindFailed;
    // TCP_FASTOPEN: opt-in. Kernel needs `net.ipv4.tcp_fastopen` set
    // to a value that includes server-side support (3 enables both).
    if (g_limits.tcp_fastopen_qlen > 0) {
        var qlen = g_limits.tcp_fastopen_qlen;
        _ = c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_FASTOPEN, @ptrCast(&qlen), @sizeOf(c_int));
    }
    if (c.listen(fd, g_limits.listen_backlog) != 0) return error.ListenFailed;
    return fd;
}

/// v1.14: systemd readiness notification. Best-effort and silent — a
/// missing/!=NOTIFY_SOCKET socket is not an error.
fn sdNotify(message: []const u8) void {
    const path_z = std.c.getenv("NOTIFY_SOCKET") orelse return;
    const path = std.mem.span(@as([*:0]const u8, @ptrCast(path_z)));
    if (path.len == 0) return;
    const fd = c.socket(c.AF_UNIX, c.SOCK_DGRAM, 0);
    if (fd < 0) return;
    defer _ = c.close(fd);

    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    const abstract = path[0] == '@';
    const src = if (abstract) path[1..] else path;
    if (src.len >= addr.sun_path.len) return;
    if (abstract) {
        addr.sun_path[0] = 0;
        @memcpy(addr.sun_path[1..][0..src.len], src);
    } else {
        @memcpy(addr.sun_path[0..src.len], src);
    }
    const addr_len: c.socklen_t = @intCast(@offsetOf(c.struct_sockaddr_un, "sun_path") + src.len + @intFromBool(!abstract) + @intFromBool(abstract));
    _ = c.sendto(fd, @ptrCast(message.ptr), message.len, 0, @ptrCast(&addr), addr_len);
}

pub fn run(
    host: []const u8,
    port: u16,
    tls_ctx: ?*tls.Ctx,
    timeouts: Timeouts,
    limits: Limits,
    obs: Observability,
    uds_path: ?[]const u8,
    inherited_listen_fd: ?c_int,
    ktls: bool,
) !void {
    g_tls_ctx = tls_ctx;
    defer g_tls_ctx = null;
    defer {
        if (g_tls_ctx) |ctx| tls.freeContext(ctx);
        for (g_tls_retired.items) |ctx| tls.freeContext(ctx);
        g_tls_retired.clearRetainingCapacity();
        g_tls_reload = null;
    }
    // v1.12 (macOS): kernel TLS is Linux-only. Forcing the flag off on
    // Darwin keeps `--ktls` accepted-but-inert there: serveSendfile's
    // existing `!g_ktls_enabled` check 500s sendfile-over-HTTPS instead
    // of emitting plaintext on a TLS socket.
    g_ktls_enabled = ktls and builtin.os.tag == .linux;
    defer g_ktls_enabled = false;
    g_timeouts = timeouts;
    defer g_timeouts = .{};
    g_limits = limits;
    defer g_limits = .{};
    g_obs = obs;
    defer g_obs = .{};

    // v1.4: cgroup memory awareness. When we're inside a memory-
    // limited cgroup (typical k8s `resources.limits.memory`), use
    // `memory.max` as a soft input to `max_concurrent_connections`.
    // Heuristic: assume ~50 KiB worst-case per concurrent request
    // (Python state + pool buffer + scratch) and never go above
    // 4× the floor estimate. If the operator set a non-default
    // `max_concurrent_connections` we leave it alone.
    if (limits.max_concurrent_connections == 1024) {
        if (readCgroupMemoryLimitBytes()) |limit_bytes| {
            // Reserve 64 MiB for Python heap + libs floor; budget
            // the rest at 50 KiB per concurrent.
            const floor_bytes: u64 = 64 * 1024 * 1024;
            if (limit_bytes > floor_bytes + (50 * 1024)) {
                const budget = (limit_bytes - floor_bytes) / (50 * 1024);
                const cap_u32: u32 = if (budget > 65535) 65535 else @intCast(budget);
                if (cap_u32 < 1024) {
                    g_limits.max_concurrent_connections = if (cap_u32 < 16) 16 else cap_u32;
                    std.log.info(
                        "saltare: cgroup memory.max={d} MiB → max_concurrent_connections={d}",
                        .{ limit_bytes / (1024 * 1024), g_limits.max_concurrent_connections },
                    );
                }
            }
        }
    }

    // v1.3: optionally raise the fd soft limit to the hard limit so
    // saltare can saturate `max_connections` without
    // bumping into the user's default fd cap.
    //
    // v1.12 (macOS): un-gated. setrlimit(RLIMIT_NOFILE) has identical
    // semantics on Darwin and the hard limit there comes from
    // kern.maxfiles, so the same code is correct. It was Linux-only for
    // historical reasons, not technical ones.
    if (limits.auto_raise_nofile) {
        var rl: c.struct_rlimit = undefined;
        if (c.getrlimit(c.RLIMIT_NOFILE, &rl) == 0) {
            if (rl.rlim_cur < rl.rlim_max) {
                rl.rlim_cur = rl.rlim_max;
                _ = c.setrlimit(c.RLIMIT_NOFILE, &rl);
            }
        }
    }

    // v1.3: optional `Server:` header override. Empty string omits
    // the header entirely. Default null = comptime saltare/<ver> line.
    if (obs.server_header) |sh| {
        if (sh.len == 0) {
            g_server_line = "";
        } else {
            const total = sh.len + "Server: \r\n".len;
            const buf = std.heap.c_allocator.alloc(u8, total) catch unreachable;
            const written = std.fmt.bufPrint(buf, "Server: {s}\r\n", .{sh}) catch unreachable;
            g_server_line_owned = buf;
            g_server_line = written;
        }
    }
    defer {
        g_server_line = "Server: " ++ SERVER_HEADER ++ "\r\n";
        if (g_server_line_owned) |b| {
            std.heap.c_allocator.free(b);
            g_server_line_owned = null;
        }
    }

    // Access log fd. Default = stderr. If a path was supplied, open()
    // it append-mode and route writes there. Failure falls back to
    // stderr with a single warning to stderr — we don't refuse to
    // serve over a log-write target.
    if (obs.access_log_path) |path_slice| {
        var path_buf: [4096]u8 = undefined;
        if (path_slice.len < path_buf.len) {
            @memcpy(path_buf[0..path_slice.len], path_slice);
            path_buf[path_slice.len] = 0;
            const fd = c.open(
                @as([*c]const u8, @ptrCast(&path_buf[0])),
                c.O_WRONLY | c.O_APPEND | c.O_CREAT | c.O_CLOEXEC,
                @as(c_uint, 0o640),
            );
            if (fd >= 0) {
                g_access_log_fd = fd;
            } else {
                std.log.warn("saltare: access_log_path open failed; falling back to stderr", .{});
            }
        }
    }
    defer if (g_access_log_fd != 2) {
        _ = c.close(g_access_log_fd);
        g_access_log_fd = 2;
    };
    g_active_conns.store(0, .seq_cst);
    defer g_active_conns.store(0, .seq_cst);
    // Clear any drain flag a prior test/process left set (e.g. a pytest
    // fixture that called `_core.request_shutdown()` while no worker
    // was running — without this reset the next `serve()` would enter
    // the main loop, immediately observe drain, and exit before binding).
    g_draining.store(false, .seq_cst);
    resetMetrics();
    rateLimitReset();

    // Multi-worker (v1.0): the master process binds + listens, then forks
    // N children that inherit the fd. When `inherited_listen_fd` is set we
    // skip bind/listen and use that fd directly. UDS unlink on shutdown
    // is the master's responsibility, not the worker's — workers shouldn't
    // remove the socket the master also serves.
    //
    // v1.3: also detect systemd socket activation. systemd's
    // `sd_listen_fds` protocol passes inherited sockets via fd 3..3+N
    // and signals it via `LISTEN_PID=<our_pid>` + `LISTEN_FDS=N`. We
    // accept exactly one socket; multiple fds is out of scope here.
    // The fd is treated as already-bound + listening; we don't try to
    // re-bind it. Skipped when `inherited_listen_fd` is set (multi-
    // worker master already bound) or `uds_path` is supplied (explicit
    // UDS path takes precedence).
    const sd_fd: ?c_int = if (inherited_listen_fd != null or uds_path != null) null else detectSystemdSocket();
    const owns_listen_fd = inherited_listen_fd == null and sd_fd == null;
    const listen_fd: c_int = if (inherited_listen_fd) |fd|
        fd
    else if (sd_fd) |fd|
        fd
    else if (uds_path) |path|
        try bindUnixSocket(path)
    else
        try bindTcpSocket(host, port, g_limits.reuse_port);
    errdefer if (owns_listen_fd) {
        _ = c.close(listen_fd);
    };
    defer if (owns_listen_fd and uds_path != null) {
        var z: [108]u8 = undefined;
        const path = uds_path.?;
        const len = @min(path.len, z.len - 1);
        @memcpy(z[0..len], path[0..len]);
        z[len] = 0;
        _ = std.c.unlink(@ptrCast(&z));
    };

    g_listen_fd.store(listen_fd, .seq_cst);
    defer g_listen_fd.store(-1, .seq_cst);

    installSignalHandlers();
    // Record process start time for `process_start_time_seconds`.
    g_process_start_unix_secs.store(@intCast(c.time(null)), .seq_cst);

    if (uds_path) |path| {
        std.log.info("saltare listening on unix:{s}", .{path});
    } else {
        std.log.info("saltare listening on {s}:{d}", .{ host, port });
    }
    if (g_limits.sd_notify) sdNotify("READY=1\n");

    // v1.11 PEP 684 groundwork: the event loop is now a re-entrant function
    // (its own Loop + Runtime + pool + wheel), so an own-GIL sub-interpreter
    // spawner can eventually run one instance per thread. The single-worker
    // and pre-fork-worker paths run exactly one.
    try serveLoop(listen_fd);

    g_draining.store(false, .seq_cst);
    if (owns_listen_fd) {
        _ = c.close(listen_fd);
    }
}

/// Re-entrant event loop, extracted from run(). Owns its Loop, Runtime,
/// buffer pool and timer wheel as locals; reads only process-shared,
/// set-once config and thread-safe atomics. Therefore safe to run one
/// instance per thread — the foundation the sub-interpreter worker model
/// will build on. Config application + bind/listen stay in run() (done
/// once, before any worker thread).
fn serveLoop(listen_fd: c_int) !void {
    var loop = try eventloop.Loop.init();
    defer loop.deinit();

    // Per-serve runtime state (stalled/WS lists, loop timing). One instance
    // per serveLoop() call keeps this state per-interpreter.
    var rt: Runtime = .{};
    loop.runtime = &rt;

    try loop.add(listen_fd, @ptrCast(&listener_marker), true, false);

    const allocator = std.heap.c_allocator;
    var rb_pool = pool_mod.Pool.init(allocator);
    defer rb_pool.deinit();

    var wheel = try timer.Wheel.init();

    const tick_ctx = TickCtx{ .loop = &loop };

    // Drain bookkeeping: stamp the moment we first see g_draining so the
    // main loop can compare against shutdown_secs without re-reading the
    // wall clock from the signal handler. -1 means "not yet draining".
    var drain_started_sec: i64 = -1;

    while (!g_should_stop.load(.seq_cst)) {
        if (g_draining.load(.seq_cst) and drain_started_sec < 0) {
            // First time we observe drain mode: stop accepting (remove
            // the listener from epoll so we don't even see EPOLLIN for
            // backlog connections), and stamp the deadline.
            drain_started_sec = @intCast(wheel.nowSec());
            loop.remove(listen_fd);
            if (g_limits.sd_notify) sdNotify("STOPPING=1\n");
            std.log.info("saltare draining: {d}s timeout, {d} active conns", .{
                g_timeouts.shutdown_secs,
                g_active_conns.load(.seq_cst),
            });
        }

        if (drain_started_sec >= 0) {
            // Drain exit conditions:
            //   - all connections gone → clean shutdown
            //   - shutdown_secs elapsed → force exit (in-flight clipped)
            if (g_active_conns.load(.seq_cst) == 0) break;
            const elapsed = @as(i64, @intCast(wheel.nowSec())) - drain_started_sec;
            if (elapsed >= @as(i64, @intCast(g_timeouts.shutdown_secs))) {
                std.log.warn("saltare drain deadline reached, {d} conns still in flight", .{
                    g_active_conns.load(.seq_cst),
                });
                break;
            }
        }

        // When connections are parked on framework setup chains we need to
        // drive the asyncio loop forward without sleeping for the full
        // 100 ms poll budget — otherwise a stalled batch of FastAPI
        // requests would each take 100 ms per await to unblock.
        // v1.7.1: cap epoll wait at the WS pump interval whenever a WS
        // connection is alive — otherwise a 100 ms idle would delay
        // `channel_layer.group_send` deliveries by up to that much.
        const ws_pump_ms: u32 = @max(g_obs.ws_pump_interval_ms, WS_PUMP_MIN_INTERVAL_MS);
        const wait_timeout: c_int = if (rt.stalled_head != null)
            0
        else if (g_ws_conns.load(.seq_cst) > 0 or rt.h2_ws_head != null)
            @intCast(ws_pump_ms)
        else
            100;
        const events = loop.wait(wait_timeout);
        var saw_event = false;
        for (events) |ev| {
            if (g_should_stop.load(.seq_cst)) break;
            saw_event = true;
            if (isListenerEvent(ev.data)) {
                // Skip listener events while draining — we already removed
                // it from epoll above; this is just paranoia for any final
                // event already in flight.
                if (drain_started_sec < 0) {
                    acceptAll(&loop, listen_fd, allocator, &rb_pool, &wheel);
                }
            } else if (ev.data) |raw| {
                const conn: *Connection = @ptrCast(@alignCast(raw));
                handleConnEvent(&loop, conn, ev);
            }
        }

        // SIGUSR1 stats dump — triggered by the operator via `kill -USR1`.
        // Single-line JSON to stderr; never throws.
        if (g_dump_stats.swap(false, .seq_cst)) dumpStats();
        if (g_runtime_reload_pending.swap(false, .seq_cst)) {
            reloadRuntimeConfig();
            reloadTls();
        }

        // Sweep expired connections. With a 100 ms epoll poll, the worst-
        // case lag past a 1 s deadline is one bucket; granularity of all
        // four configurable timeouts is therefore ±1 s.
        wheel.tick(wheel.nowSec(), tick_ctx, fireExpired);

        // Hint long-idle pool buffers to the kernel via MADV_DONTNEED so
        // RSS recovers after a traffic peak. Cost: O(free_list_size)
        // pointer-chase per loop iteration. Linux only; macOS no-ops.
        rb_pool.sweepIdle(monoNs());

        // Idle maintenance: when the loop has been quiet for ~3 seconds
        // (30 ticks of 100 ms with no events and nothing in-flight),
        // run a Python `gc.collect(2)` + `malloc_trim(0)` to release
        // fragmentation accumulated during the previous burst. Cheap
        // when nothing's accumulated, expensive enough during a peak
        // that gating it on idle-only matters. Skipped during graceful
        // drain so we don't spend time GC'ing on the way out.
        if (saw_event or g_in_flight.load(.seq_cst) > 0 or drain_started_sec >= 0) {
            rt.idle_ticks = 0;
        } else {
            rt.idle_ticks += 1;
            if (rt.idle_ticks == IDLE_GC_TICKS) {
                bridge.idleMaintenance();
                if (comptime builtin.os.tag == .linux) {
                    _ = malloc_trim(0);
                }
            }
        }

        // Drive any stalled HTTP dispatches forward. One global asyncio
        // pump advances every parked Task by one step; we then walk the
        // stalled list and harvest each one's output. Connections that
        // got chunks transition back to .writing; those still parked
        // re-link themselves on the next stall path.
        if (rt.stalled_head != null) drainStalled(&loop);

        // v1.7.1: periodic asyncio pump for live WebSocket connections.
        // Without it, `channel_layer.group_send(...)` queues a message
        // but the consumer's `await receive_queue.get()` never resumes
        // (no inbound socket activity → no `_pump_once` call → loop
        // stays idle). Daphne avoids this by keeping `run_forever()`
        // in a dedicated thread; saltare ticks here. Skipped when no
        // WS conn is live (zero overhead on plain HTTP deployments).
        if (g_ws_conns.load(.seq_cst) > 0 or rt.h2_ws_head != null) {
            const now_ns = monoNs();
            const interval_ns: i64 = @as(i64, ws_pump_ms) * std.time.ns_per_ms;
            if (now_ns - rt.last_ws_pump_ns >= interval_ns) {
                bridge.httpGlobalPump();
                rt.last_ws_pump_ns = now_ns;
                drainWsOutbound(&loop);
                drainH2WsOutbound(&loop);
            }
        }
    }

}

fn drainStalled(loop: *eventloop.Loop) void {
    bridge.httpGlobalPump();

    // Snapshot the head — connections may unlink themselves as we iterate
    // (transition back to .writing or get destroyed by an error path).
    var node = loopRuntime(loop).stalled_head;
    while (node) |conn| {
        const next = conn.stalled_next;
        unlinkStalled(conn);
        // The Task may have produced wire bytes; harvest them. If it's
        // still parked, doWrite's stall path will re-link us.
        if (conn.state == .http2) {
            if (h2AnyActive(conn) or h2AnyBlocked(conn) or conn.write_pos < conn.write_buf.len) {
                loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                    node = next;
                    continue;
                };
                doWrite(loop, conn);
            }
        } else if (conn.dispatch_active and conn.dispatch_handle != 0) {
            // Switch back to WANT_WRITE; doWrite will drain + try writing.
            // If there's nothing to write yet and the Task is still
            // parked, doWrite re-stalls (re-links + flips back to
            // WANT_READ).
            conn.state = .writing;
            loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                loop.remove(conn.fd);
                conn.destroy();
                node = next;
                continue;
            };
            doWrite(loop, conn);
        }
        node = next;
    }
}

const TickCtx = struct { loop: *eventloop.Loop };

fn fireExpired(ctx: TickCtx, node: *timer.Node) void {
    const conn: *Connection = @fieldParentPtr("timer_node", node);
    if (conn.data == .websocket) {
        // WS keepalive: a fire means either "send a ping" or "we've
        // gone too long without any inbound frame, give up". The cutoff
        // is twice the ping interval — one missed pong is a network
        // hiccup, two is a dead connection.
        const idle_ns = monoNs() - conn.data.websocket.last_activity_ns;
        const close_threshold = @as(i64, @intCast(g_timeouts.ws_keepalive_secs)) * 2 * std.time.ns_per_s;
        if (conn.data.websocket.last_activity_ns != 0 and idle_ns >= close_threshold) {
            wsTeardown(ctx.loop, conn);
            return;
        }
        // Send ping, re-arm for the next interval. The ping is the
        // smallest legal WS control frame (no payload, FIN=1).
        sendControlFrame(conn, .ping, "") catch {
            wsTeardown(ctx.loop, conn);
            return;
        };
        flushOutbound(ctx.loop, conn);
        conn.armTimer(g_timeouts.ws_keepalive_secs);
        return;
    }
    ctx.loop.remove(conn.fd);
    conn.destroy();
}

fn acceptAll(
    loop: *eventloop.Loop,
    listen_fd: c_int,
    allocator: std.mem.Allocator,
    p: *pool_mod.Pool,
    wheel: *timer.Wheel,
) void {
    while (true) {
        var addr_storage: c.struct_sockaddr_storage = undefined;
        var addr_len: c_uint = @sizeOf(c.struct_sockaddr_storage);
        const client = acceptOne(
            listen_fd,
            @ptrCast(&addr_storage),
            &addr_len,
        );
        if (client < 0) return; // EAGAIN: drained the backlog

        // Bound the number of in-flight connections. We have to accept the
        // socket to drain the kernel backlog, but if we're already at the
        // configured cap we close it immediately — the client sees a
        // server-side connection close (no orderly HTTP response, since
        // we haven't read anything yet).
        if (g_active_conns.load(.seq_cst) >= g_limits.max_concurrent_connections) {
            _ = c.close(client);
            continue;
        }
        _ = g_active_conns.fetchAdd(1, .seq_cst);

        const conn = Connection.create(allocator, p, client, wheel, loopRuntime(loop)) catch {
            _ = c.close(client);
            _ = g_active_conns.fetchSub(1, .seq_cst);
            continue;
        };
        if (peerKey(&addr_storage)) |key| {
            conn.peer_key = key;
            conn.has_peer_key = true;
            const sa: *const c.struct_sockaddr = @ptrCast(@alignCast(&addr_storage));
            if (sa.sa_family == c.AF_INET) {
                const sin: *const c.struct_sockaddr_in = @ptrCast(@alignCast(&addr_storage));
                conn.peer_port = std.mem.bigToNative(u16, sin.sin_port);
            } else if (sa.sa_family == c.AF_INET6) {
                const sin6: *const c.struct_sockaddr_in6 = @ptrCast(@alignCast(&addr_storage));
                conn.peer_port = std.mem.bigToNative(u16, sin6.sin6_port);
            }
            // Per-IP connection cap. Decision is taken now, before
            // SSL handshake or any Python work — over-cap peers pay
            // the cheapest possible cost (a TCP RST). Skipped when
            // `proxy_protocol` is on — the real client IP isn't
            // known yet (TCP peer is the proxy); the cap is re-checked
            // after the PROXY header is parsed.
            if (!g_obs.proxy_protocol) {
                const acq = perIpConnAcquire(&conn.peer_key, monoNs());
                if (acq.over_cap) {
                    conn.destroy();
                    continue;
                }
                conn.rl_entry_idx = acq.entry_idx;
            }
        }
        // Disable Nagle: most ASGI responses are a single small chunk,
        // so coalescing 40 ms before flushing only adds latency. Best-
        // effort — failure isn't worth tearing the connection down. UDS
        // sockets ignore this option (TCP-only setsockopt).
        var tcp_nodelay: c_int = 1;
        _ = c.setsockopt(
            client,
            c.IPPROTO_TCP,
            c.TCP_NODELAY,
            @ptrCast(&tcp_nodelay),
            @sizeOf(c_int),
        );
        // SO_KEEPALIVE: kernel sends periodic probes on idle connections
        // so dead peers (NAT timeouts, mobile-network drops, hard
        // crashes) don't hold a Connection struct hostage for the full
        // `keep_alive_secs` window. Default kernel cadence is generous
        // (~2 hours idle then probes), but it's strictly better than
        // nothing and the wakeup is free for live connections.
        _ = c.setsockopt(
            client,
            c.SOL_SOCKET,
            c.SO_KEEPALIVE,
            @ptrCast(&tcp_nodelay),
            @sizeOf(c_int),
        );
        // Tunable keepalive cadence — only set the values the operator
        // explicitly opted into. Kernel defaults (7200 s idle, 75 s
        // interval, 9 probes) are usually fine for LAN traffic but too
        // generous for mobile / NAT-heavy fronts.
        //
        // v1.12 (macOS): the idle knob has a different name there.
        // Linux calls it TCP_KEEPIDLE; Darwin has never had it and spells
        // the same idea TCP_KEEPALIVE, while TCP_KEEPINTVL and
        // TCP_KEEPCNT keep their names. TCP_KEEPALIVE collides with the
        // SO_KEEPALIVE socket option above only in name — the option
        // *level* differs (IPPROTO_TCP vs SOL_SOCKET), so there is no
        // ambiguity at the setsockopt call.
        if (g_limits.tcp_keepidle > 0) {
            var v = g_limits.tcp_keepidle;
            if (comptime builtin.os.tag == .linux) {
                _ = c.setsockopt(client, c.IPPROTO_TCP, c.TCP_KEEPIDLE, @ptrCast(&v), @sizeOf(c_int));
            } else {
                _ = c.setsockopt(client, c.IPPROTO_TCP, c.TCP_KEEPALIVE, @ptrCast(&v), @sizeOf(c_int));
            }
        }
        if (g_limits.tcp_keepintvl > 0) {
            var v = g_limits.tcp_keepintvl;
            _ = c.setsockopt(client, c.IPPROTO_TCP, c.TCP_KEEPINTVL, @ptrCast(&v), @sizeOf(c_int));
        }
        if (g_limits.tcp_keepcnt > 0) {
            var v = g_limits.tcp_keepcnt;
            _ = c.setsockopt(client, c.IPPROTO_TCP, c.TCP_KEEPCNT, @ptrCast(&v), @sizeOf(c_int));
        }
        // v1.12 (macOS): TCP_USER_TIMEOUT is a Linux extension with no
        // portable equivalent — Darwin has no per-socket unacknowledged-
        // data deadline, and `TCP_USER_TIMEOUT` there is not available to
        // third-party sockets. Silently skipped rather than warned about:
        // it is an opt-in tuning knob, and the keepalive cadence above
        // already bounds how long a dead peer is held open.
        if (g_limits.tcp_user_timeout_ms > 0 and comptime builtin.os.tag == .linux) {
            var v: c_uint = @intCast(g_limits.tcp_user_timeout_ms);
            _ = c.setsockopt(client, c.IPPROTO_TCP, c.TCP_USER_TIMEOUT, @ptrCast(&v), @sizeOf(c_uint));
        }

        // For TLS: attach a fresh SSL session to the new fd and start the
        // handshake on the next event. SSL_accept will signal WANT_READ on
        // an empty socket, which is exactly what we need.
        if (g_tls_ctx) |ctx| {
            if (tls.newSsl(ctx, client)) |ssl| {
                conn.ssl = ssl;
                conn.state = .handshaking;
            } else {
                conn.destroy();
                continue;
            }
        }

        // PROXY protocol v1 handshake. Read the line plaintext from
        // the socket BEFORE TLS is started (the LB sends it as the
        // first thing after the TCP handshake). State transitions to
        // .handshaking / .reading once parsed.
        if (g_obs.proxy_protocol) {
            conn.state = .proxy_pending;
        }

        loop.add(client, @ptrCast(conn), true, false) catch {
            conn.destroy();
            continue;
        };

        // Slowloris guard: bound the time spent reaching "headers parsed"
        // (or, for TLS, finishing the handshake before headers).
        conn.armTimer(g_timeouts.header_secs);
    }
}

fn handleConnEvent(loop: *eventloop.Loop, conn: *Connection, ev: eventloop.Event) void {
    if (ev.closed) {
        if (conn.data == .websocket) {
            wsTeardown(loop, conn);
        } else {
            loop.remove(conn.fd);
            conn.destroy();
        }
        return;
    }
    // For TLS, OpenSSL's renegotiation can flip what kind of event it wants
    // (read vs write) mid-stream. We always advance based on `state`, not on
    // which event woke us — the connRead / connWrite helpers map back to
    // EPOLL interest after each call.
    switch (conn.state) {
        .proxy_pending => if (ev.readable or ev.writable) doProxyV1(loop, conn),
        .handshaking => doHandshake(loop, conn),
        .reading => if (ev.readable or ev.writable) doRead(loop, conn),
        // HTTP/2 interleaves incoming frames and outgoing response frames on a
        // single connection (the state never flips to .writing the way HTTP/1.1
        // does). Route by the event: a writable wake drains queued response
        // frames through doWrite; otherwise process incoming frames. Without
        // the writable→doWrite arm, response frames queued in write_buf were
        // never flushed (doReadHttp2 only reads).
        .http2 => {
            if (ev.writable) {
                doWrite(loop, conn);
            } else if (ev.readable) {
                doReadHttp2(loop, conn);
            }
        },
        // v1.14: while a request body is still streaming, readable events
        // must keep feeding `streamReceiveMore` (via doReadHttp). Routing
        // every readable event to doWrite here was a deadlock: dispatch
        // leaves the connection in .writing, so the rest of the body was
        // never read and any Content-Length above the read buffer hung.
        .writing => {
            if (conn.body_streaming and ev.readable) {
                doRead(loop, conn);
            } else if (ev.readable or ev.writable) {
                doWrite(loop, conn);
            }
        },
        // v1.12: drain-and-throw-away phase after a 414/431. Only a
        // readable event matters; writability is not registered.
        .discarding => if (ev.readable) doDiscard(loop, conn),
    }
}

/// v1.12: the request head was rejected (414 URI Too Long, 431 Request
/// Header Fields Too Large) while the client was still sending it, so the
/// socket's receive queue still holds the tail of the request. Closing at
/// that point makes the kernel emit RST rather than FIN, and the RST
/// discards the response we just wrote — the client reports "connection
/// reset" instead of the status code that would have told it exactly what
/// to fix. That is a bad trade for a server whose head ceiling is far
/// tighter than the competition's: a request uvicorn serves happily can
/// land here.
///
/// So drain a bounded amount first, then close cleanly. Anything still
/// queued when `discard_budget` runs out is dropped and the close RSTs,
/// which is the correct outcome for a peer that will not stop sending.
/// `fireExpired` closes the connection if the timer is what fires.
fn doDiscard(loop: *eventloop.Loop, conn: *Connection) void {
    var scratch: [4096]u8 = undefined;
    var left: usize = conn.discard_left;
    while (left > 0) {
        const want = @min(left, scratch.len);
        const n = c.read(conn.fd, @ptrCast(scratch[0..want].ptr), want);
        // Peer closed: the receive queue is empty, so close() is clean.
        if (n == 0) break;
        if (n < 0) return; // EAGAIN — wait for the next readable event.
        left -= @intCast(n);
    }
    conn.discard_left = @intCast(left);
    loop.remove(conn.fd);
    conn.destroy();
}

/// Enter `.discarding` once the error response is fully flushed. Callers
/// must have already written it — we only re-arm the read side here.
fn startDiscard(loop: *eventloop.Loop, conn: *Connection) void {
    conn.state = .discarding;
    conn.discard_left = discard_budget;
    // Wall-clock bound, independent of the byte budget, so a peer that
    // trickles a byte at a time cannot hold the connection open.
    conn.armTimer(discard_secs);
    loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
        loop.remove(conn.fd);
        conn.destroy();
    };
}

/// True for the two statuses that mean "your head was too big for us to
/// finish reading", i.e. the ones where the peer is likely mid-send.
/// Keyed off `response_status` rather than a new field so the drain
/// costs no memory on the paths that never use it.
fn headRejected(status: u16) bool {
    return status == 414 or status == 431;
}

/// PROXY-protocol v2 binary signature: 12 bytes the LB sends before
/// any other byte. Lets us auto-detect v1 (text) vs v2 from the first
/// 12 bytes — v1 starts `"PROXY "`, v2 starts with this signature.
const PROXY_V2_SIG = "\r\n\r\n\x00\r\nQUIT\n";

/// Read + parse the PROXY-protocol v1 (text) or v2 (binary) header.
/// Called repeatedly from the main loop until the header completes.
/// Once parsed, replaces `conn.peer_key` with the source-side address
/// from the header, re-checks the per-IP connection cap, and
/// transitions to `.handshaking` (TLS) or `.reading` (plain). Bytes
/// received past the PROXY header are kept in `read_buf` for the HTTP
/// parser to consume on the next iteration. We use the regular
/// `read_buf` pool rather than a per-conn dedicated buffer so a
/// connection that never sends the PROXY line costs no extra RAM.
fn doProxyV1(loop: *eventloop.Loop, conn: *Connection) void {
    conn.ensureBuffer() catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    const data = conn.read_buf.?.data;

    // Read more if needed. v1 max = 107 bytes; v2 = 16 + payload (max
    // 255 + extras). Read up to 256 bytes and parse what we have.
    const READ_CAP: usize = 256;
    while (conn.read_total < READ_CAP) {
        const remaining = data[conn.read_total..@min(data.len, READ_CAP)];
        if (remaining.len == 0) break;
        const cret = c.read(conn.fd, @ptrCast(remaining.ptr), remaining.len);
        if (cret == 0) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        if (cret < 0) return; // EAGAIN
        conn.read_total += @intCast(cret);
        // Stop reading early when we have a complete header.
        if (conn.read_total >= PROXY_V2_SIG.len and
            std.mem.eql(u8, data[0..PROXY_V2_SIG.len], PROXY_V2_SIG))
        {
            // v2 — need 16 header bytes + payload length.
            if (conn.read_total < 16) continue;
            const len_hi: usize = data[14];
            const len_lo: usize = data[15];
            const total = 16 + (len_hi << 8) + len_lo;
            if (conn.read_total >= total) break;
            if (total > READ_CAP) {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            }
        } else {
            // v1 — terminator is \r\n.
            if (std.mem.indexOfPos(u8, data[0..conn.read_total], 0, "\r\n") != null) break;
            if (conn.read_total >= 108) break;
        }
    }

    var consumed: usize = 0;
    if (conn.read_total >= PROXY_V2_SIG.len and
        std.mem.eql(u8, data[0..PROXY_V2_SIG.len], PROXY_V2_SIG))
    {
        // PROXY v2 binary header: 12-byte sig, ver+cmd byte, fam+proto
        // byte, 2-byte length, then variable-length address block.
        if (conn.read_total < 16) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        const ver_cmd = data[12];
        const fam_proto = data[13];
        const len_hi: usize = data[14];
        const len_lo: usize = data[15];
        const payload_len = (len_hi << 8) + len_lo;
        const total = 16 + payload_len;
        if (conn.read_total < total) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        // ver_cmd: high nibble = version (must be 2), low = command
        // (0 LOCAL — health-check, ignore addr; 1 PROXY).
        if ((ver_cmd >> 4) != 2) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        const cmd = ver_cmd & 0x0F;
        const family = fam_proto >> 4;
        if (cmd == 1) {
            // Real PROXY connection. Decode src by family.
            // family 1 = AF_INET, 2 = AF_INET6.
            if (family == 1 and payload_len >= 12) {
                var key: [16]u8 = std.mem.zeroes([16]u8);
                key[10] = 0xff;
                key[11] = 0xff;
                @memcpy(key[12..16], data[16..20]); // src IPv4
                conn.peer_key = key;
                conn.has_peer_key = true;
                conn.peer_port = (@as(u16, data[24]) << 8) | data[25];
            } else if (family == 2 and payload_len >= 36) {
                var key: [16]u8 = undefined;
                @memcpy(&key, data[16..32]); // src IPv6
                conn.peer_key = key;
                conn.has_peer_key = true;
                conn.peer_port = (@as(u16, data[24]) << 8) | data[25];
            }
            // family 0 (UNSPEC) or 3 (AF_UNIX): keep TCP peer.
        }
        consumed = total;
        _ = g_proxy_proto_accepted_v2_total.fetchAdd(1, .seq_cst);
    } else {
        // PROXY v1 text format.
        const buf = data[0..conn.read_total];
        const crlf = std.mem.indexOfPos(u8, buf, 0, "\r\n") orelse {
            if (conn.read_total < 107) return; // keep reading
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        const line = buf[0..crlf];

        if (line.len < 6 or !std.mem.eql(u8, line[0..6], "PROXY ")) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }

        var it = std.mem.tokenizeScalar(u8, line[6..], ' ');
        const family = it.next() orelse {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        if (std.mem.eql(u8, family, "UNKNOWN")) {
            // No reliable client IP; keep TCP peer.
        } else if (std.mem.eql(u8, family, "TCP4") or std.mem.eql(u8, family, "TCP6")) {
            const src_str = it.next() orelse {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            if (parseFirstForwardedIp(src_str)) |key| {
                conn.peer_key = key;
                conn.has_peer_key = true;
                _ = it.next(); // destination address
                if (it.next()) |sport_str| {
                    conn.peer_port = std.fmt.parseInt(u16, std.mem.trim(u8, sport_str, " \t"), 10) catch 0;
                }
            }
        } else {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        consumed = crlf + 2;
        _ = g_proxy_proto_accepted_v1_total.fetchAdd(1, .seq_cst);
    }

    // Re-check the per-IP connection cap now that we know the real
    // client. Skipped at accept-time when proxy_protocol is on.
    if (g_limits.max_connections_per_ip > 0 and conn.has_peer_key) {
        const acq = perIpConnAcquire(&conn.peer_key, monoNs());
        if (acq.over_cap) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        conn.rl_entry_idx = acq.entry_idx;
    }

    // Compact the read buffer past the PROXY header. Subsequent bytes
    // (the HTTP request, if any has arrived already) start at index 0.
    const leftover = conn.read_total - consumed;
    if (leftover > 0) {
        std.mem.copyForwards(u8, data[0..leftover], data[consumed .. consumed + leftover]);
    }
    conn.read_total = leftover;

    // Transition to the next phase. TLS connections do the handshake
    // first; plaintext go straight to reading HTTP.
    if (conn.ssl != null) {
        conn.state = .handshaking;
        doHandshake(loop, conn);
    } else {
        conn.state = .reading;
        // If the HTTP request arrived in the same packet as the PROXY
        // line, kick the parser immediately — there is no further read
        // event coming, because those bytes are already sitting in the
        // buffer rather than in the kernel.
        //
        // v1.12: this used to call doReadHttp, which is the wrong entry
        // point for pre-buffered bytes. doReadHttp's loop always attempts
        // a read *before* it parses, and bails out on EAGAIN — so with the
        // request head already in the buffer, connRead returned EAGAIN,
        // doReadHttp returned without ever parsing, and the request hung
        // until the header timeout. Reproduced by any L4 load balancer
        // that coalesces the PROXY header and the client's request into
        // one segment. tryParsePipelined is the existing path for "a
        // request is already fully buffered" (see keepAliveReset), and it
        // leaves the connection registered for read when the head turns
        // out to be incomplete, so a split header still works.
        //
        // The TLS branch above does not need the same treatment: a TLS
        // client cannot have its request bytes in the buffer before the
        // handshake completes, so `leftover` is always 0 there in
        // practice.
        if (leftover > 0) tryParsePipelined(loop, conn);
    }
}

fn doHandshake(loop: *eventloop.Loop, conn: *Connection) void {
    const ssl = conn.ssl.?;
    switch (tls.handshake(ssl)) {
        .ok => {
            // v1.6: count completed TLS handshakes + session reuses for
            // /metrics. A second .ok event for the same connection would
            // be the rare TLS-renegotiation case; we don't try to filter
            // it out — the counter is a rate, not an exact handshake-per-
            // accept tally.
            _ = g_tls_handshakes_total.fetchAdd(1, .seq_cst);
            if (tls.sessionReused(ssl)) {
                _ = g_tls_session_reuse_total.fetchAdd(1, .seq_cst);
            }
            // v1.9: check ALPN for HTTP/2 negotiation.
            if (tls.negotiatedAlpn(ssl)) |proto| {
                if (std.mem.eql(u8, proto, "h2")) {
                    initHttp2Conn(loop, conn);
                    return;
                }
            }
            conn.state = .reading;
            loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
                loop.remove(conn.fd);
                conn.destroy();
            };
        },
        .want_read => {
            loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
                loop.remove(conn.fd);
                conn.destroy();
            };
        },
        .want_write => {
            loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                loop.remove(conn.fd);
                conn.destroy();
            };
        },
        .closed, .fatal => {
            loop.remove(conn.fd);
            conn.destroy();
        },
    }
}

/// Plaintext or TLS read. Returns one of:
///   - .ok with `n` bytes appended to `buf`
///   - .would_block / .want_read: caller should keep epoll on read
///   - .want_write: caller should switch epoll to write (TLS renegotiation)
///   - .closed / .fatal: caller should close the connection
const IoStatus = enum { ok, would_block, want_read, want_write, closed, fatal };

fn connRead(conn: *Connection, buf: []u8) struct { status: IoStatus, n: usize } {
    if (conn.ssl) |ssl| {
        const r = tls.read(ssl, buf);
        return .{
            .status = switch (r.status) {
                .ok => .ok,
                .want_read => .want_read,
                .want_write => .want_write,
                .closed => .closed,
                .fatal => .fatal,
            },
            .n = r.n,
        };
    }
    const cret = c.read(conn.fd, @ptrCast(buf.ptr), buf.len);
    if (cret == 0) return .{ .status = .closed, .n = 0 };
    if (cret < 0) return .{ .status = .would_block, .n = 0 };
    return .{ .status = .ok, .n = @intCast(cret) };
}

fn connWrite(conn: *Connection, buf: []const u8) struct { status: IoStatus, n: usize } {
    if (conn.ssl) |ssl| {
        const r = tls.write(ssl, buf);
        return .{
            .status = switch (r.status) {
                .ok => .ok,
                .want_read => .want_read,
                .want_write => .want_write,
                .closed => .closed,
                .fatal => .fatal,
            },
            .n = r.n,
        };
    }
    const cret = c.write(conn.fd, @ptrCast(buf.ptr), buf.len);
    if (cret == 0) return .{ .status = .closed, .n = 0 };
    if (cret < 0) return .{ .status = .would_block, .n = 0 };
    return .{ .status = .ok, .n = @intCast(cret) };
}

/// Honour `Expect: 100-continue` by writing the interim response straight
/// to the socket. Called between parse-success and body-wait. Synchronous —
/// the 25-byte preamble effectively never returns EAGAIN on a fresh
/// connection. Returns false on any I/O failure so the caller can tear
/// the connection down.
fn sendContinue(conn: *Connection) bool {
    const preamble = "HTTP/1.1 100 Continue\r\n\r\n";
    var written: usize = 0;
    while (written < preamble.len) {
        const r = connWrite(conn, preamble[written..]);
        switch (r.status) {
            .ok => written += r.n,
            else => return false,
        }
    }
    return true;
}

/// True iff the request advertised `Expect: 100-continue` (case-insensitive,
/// surrounding whitespace tolerated). RFC 7231 §5.1.1.
fn wantsExpectContinue(req: http.Request) bool {
    const v = req.header("expect") orelse return false;
    const trimmed = std.mem.trim(u8, v, " \t");
    return std.ascii.eqlIgnoreCase(trimmed, "100-continue");
}

// ===================================================================
// HTTP/2 Support (v1.9)
// ===================================================================

fn h2Map(conn: *Connection) !*std.AutoHashMap(u31, *H2Stream) {
    if (conn.h2_streams) |m| return m;
    const m = try conn.allocator.create(std.AutoHashMap(u31, *H2Stream));
    m.* = std.AutoHashMap(u31, *H2Stream).init(conn.allocator);
    conn.h2_streams = m;
    return m;
}

fn h2RemoveStream(conn: *Connection, id: u31, abort_dispatch: bool) void {
    const map = conn.h2_streams orelse return;
    const entry = map.fetchRemove(id) orelse return;
    const st = entry.value;
    if (abort_dispatch and st.active and st.handle != 0) {
        _ = bridge.httpDispatchAbort(st.handle);
    }
    if (st.request_in_flight) {
        _ = g_in_flight.fetchSub(1, .seq_cst);
        st.request_in_flight = false;
    }
    if (st.response_status != 0) updateStatusCounters(st.response_status);
    st.tc.deinit();
    conn.allocator.destroy(st.tc);
    conn.allocator.destroy(st);
}

fn h2TranscodeStream(
    conn: *Connection,
    st: *H2Stream,
    chunks: []const u8,
    done: bool,
) bool {
    if (chunks.len == 0 and !done) return true;
    if (chunks.len > 0 and st.response_status == 0) {
        st.response_status = parseStatus(chunks);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(conn.allocator);
    if (chunks.len > 0) st.tc.feed(chunks, &out) catch return false;
    if (done) st.tc.finish(&out) catch return false;
    if (out.items.len > 0 and !appendWriteBuf(conn, out.items)) return false;
    st.active = !done;
    if (done) st.handle = 0;
    return true;
}

fn h2WsMap(conn: *Connection) !*std.AutoHashMap(u31, *H2Ws) {
    if (conn.h2_ws_streams) |m| return m;
    const m = try conn.allocator.create(std.AutoHashMap(u31, *H2Ws));
    m.* = std.AutoHashMap(u31, *H2Ws).init(conn.allocator);
    conn.h2_ws_streams = m;
    return m;
}

fn h2AnyWs(conn: *Connection) bool {
    const map = conn.h2_ws_streams orelse return false;
    return map.count() > 0;
}

fn h2RemoveWs(conn: *Connection, id: u31) void {
    const map = conn.h2_ws_streams orelse return;
    const entry = map.fetchRemove(id) orelse return;
    const ws_stream = entry.value;
    const final = bridge.wsDisconnect(ws_stream.handle, 1000, conn.allocator);
    if (final.len > 0) conn.allocator.free(final);
    ws_stream.buf.deinit(conn.allocator);
    ws_stream.pending.deinit(conn.allocator);
    conn.allocator.destroy(ws_stream);
    if (map.count() == 0) unlinkH2Ws(conn);
}

fn h2FlushWs(conn: *Connection, ws_stream: *H2Ws) bool {
    const h2c = conn.h2_conn orelse return false;
    while (ws_stream.pending.items.len > 0) {
        const max_frame = h2c.settings.max_frame_size;
        const window = @min(ws_stream.send_window, h2c.send_conn_window);
        if (window <= 0) break;
        const take: usize = @intCast(@min(
            @min(ws_stream.pending.items.len, max_frame),
            @as(usize, @intCast(window)),
        ));
        const frame = h2.Frame.build(
            conn.allocator,
            h2.HTTP2_FRAME_TYPE_DATA,
            0,
            ws_stream.id,
            ws_stream.pending.items[0..take],
        ) catch return false;
        defer conn.allocator.free(frame);
        if (!appendWriteBuf(conn, frame)) return false;
        ws_stream.send_window -= @intCast(take);
        h2c.send_conn_window -= @intCast(take);
        const rest = ws_stream.pending.items.len - take;
        std.mem.copyForwards(u8, ws_stream.pending.items[0..rest], ws_stream.pending.items[take..]);
        ws_stream.pending.shrinkRetainingCapacity(rest);
    }
    return true;
}

fn h2QueueWs(conn: *Connection, ws_stream: *H2Ws, payload: []const u8) bool {
    ws_stream.pending.appendSlice(conn.allocator, payload) catch return false;
    return h2FlushWs(conn, ws_stream);
}

fn h2FlushAllWs(conn: *Connection) bool {
    const map = conn.h2_ws_streams orelse return true;
    var it = map.valueIterator();
    while (it.next()) |ws_ptr| {
        if (!h2FlushWs(conn, ws_ptr.*)) return false;
    }
    return true;
}


fn h2SendWsAccept(conn: *Connection, id: u31, status: []const u8, subprotocol: []const u8, extensions: []const u8) bool {
    var headers: [3]h2_encoder.Header = undefined;
    var n: usize = 0;
    headers[n] = .{ .name = ":status", .value = status };
    n += 1;
    if (subprotocol.len > 0) {
        headers[n] = .{ .name = "sec-websocket-protocol", .value = subprotocol };
        n += 1;
    }
    if (extensions.len > 0) {
        headers[n] = .{ .name = "sec-websocket-extensions", .value = extensions };
        n += 1;
    }
    const block = h2_encoder.Encoder.encode(headers[0..n], conn.allocator) catch return false;
    defer conn.allocator.free(block);
    const frame = h2.Frame.build(
        conn.allocator,
        h2.HTTP2_FRAME_TYPE_HEADERS,
        h2.HTTP2_FLAG_END_HEADERS,
        id,
        block,
    ) catch return false;
    defer conn.allocator.free(frame);
    return appendWriteBuf(conn, frame);
}

/// Build an HTTP/1.1 request line + headers from the h2 pseudo-headers so
/// the existing `http.parse` + `bridge.wsOpen` pipeline can be reused.
fn h2SyntheticWsRequest(conn: *Connection, headers: []const h2.Header) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(conn.allocator);
    var path: []const u8 = "/";
    var authority: []const u8 = "";
    for (headers) |hdr| {
        if (std.mem.eql(u8, hdr.name, ":path")) path = hdr.value;
        if (std.mem.eql(u8, hdr.name, ":authority")) authority = hdr.value;
    }
    out.appendSlice(conn.allocator, "GET ") catch return null;
    out.appendSlice(conn.allocator, path) catch return null;
    out.appendSlice(conn.allocator, " HTTP/1.1\r\n") catch return null;
    if (authority.len > 0) {
        out.appendSlice(conn.allocator, "host: ") catch return null;
        out.appendSlice(conn.allocator, authority) catch return null;
        out.appendSlice(conn.allocator, "\r\n") catch return null;
    }
    for (headers) |hdr| {
        if (hdr.name.len == 0 or hdr.name[0] == ':') continue;
        if (std.mem.eql(u8, hdr.name, "host")) continue;
        out.appendSlice(conn.allocator, hdr.name) catch return null;
        out.appendSlice(conn.allocator, ": ") catch return null;
        out.appendSlice(conn.allocator, hdr.value) catch return null;
        out.appendSlice(conn.allocator, "\r\n") catch return null;
    }
    out.appendSlice(conn.allocator, "\r\n") catch return null;
    return out.toOwnedSlice(conn.allocator) catch null;
}

fn h2StartWebSocket(loop: *eventloop.Loop, conn: *Connection, result: h2.FrameResult) void {
    const headers = result.headers orelse return;
    const req_buf = h2SyntheticWsRequest(conn, headers.items) orelse {
        _ = h2SendWsAccept(conn, result.stream_id, "400", "", "");
        return;
    };
    defer conn.allocator.free(req_buf);
    var http_headers: [http.max_headers]http.Header = undefined;
    const req = http.parse(req_buf, &http_headers) catch {
        var rst: ?[]u8 = null;
        if (conn.h2_conn) |h2c| {
            rst = h2c.buildRstStream(result.stream_id, h2.HTTP2_ERROR_PROTOCOL_ERROR) catch null;
        }
        if (rst) |frame| {
            _ = appendWriteBuf(conn, frame);
            conn.allocator.free(frame);
        }
        return;
    };
    var client_buf: [64]u8 = undefined;
    const client_host = peerIpString(conn, &client_buf);
    const opened = bridge.wsOpen(req, client_host, conn.peer_port, "2", conn.allocator) orelse {
        return;
    };
    const alloc = conn.allocator;
    defer if (opened.subprotocol.len > 0) alloc.free(opened.subprotocol);
    defer if (opened.extensions.len > 0) alloc.free(opened.extensions);
    defer if (opened.close_reason.len > 0) alloc.free(opened.close_reason);

    if (!opened.accepted) {
        if (opened.frames.len > 0) alloc.free(opened.frames);
        _ = h2SendWsAccept(conn, result.stream_id, "403", "", "");
        return;
    }
    const map = h2WsMap(conn) catch {
        if (opened.frames.len > 0) alloc.free(opened.frames);
        return;
    };
    const ws_stream = alloc.create(H2Ws) catch {
        if (opened.frames.len > 0) alloc.free(opened.frames);
        return;
    };
    ws_stream.* = .{
        .id = result.stream_id,
        .handle = opened.handle,
        .buf = .empty,
        .send_window = if (conn.h2_conn) |hc| @intCast(hc.peer_initial_window) else 65535,
    };
    map.put(result.stream_id, ws_stream) catch {
        alloc.destroy(ws_stream);
        if (opened.frames.len > 0) alloc.free(opened.frames);
        return;
    };
    if (!h2SendWsAccept(conn, result.stream_id, "200", opened.subprotocol, opened.extensions)) {
        h2RemoveWs(conn, result.stream_id);
        return;
    }
    if (opened.frames.len > 0) {
        _ = h2QueueWs(conn, ws_stream, opened.frames);
        alloc.free(opened.frames);
    }
    // Keep the connection on the periodic WS pump so server-push frames are
    // flushed even when the client sends nothing.
    linkH2Ws(conn);
    if (conn.write_pos < conn.write_buf.len) {
        loop.modify(conn.fd, @ptrCast(conn), false, true) catch {};
    }
}

fn h2WsPushData(conn: *Connection, result: h2.FrameResult) void {
    const data_chunk = result.data orelse return;
    const map = conn.h2_ws_streams orelse return;
    const ws_stream = map.get(result.stream_id) orelse return;
    ws_stream.buf.appendSlice(conn.allocator, data_chunk) catch {
        h2RemoveWs(conn, result.stream_id);
        return;
    };
    while (true) {
        const parsed = ws.parseHeader(ws_stream.buf.items);
        switch (parsed) {
            .needs_more => break,
            .invalid => {
                h2RemoveWs(conn, result.stream_id);
                return;
            },
            .ok => |hdr| {
                const total = hdr.header_len + hdr.payload_len;
                if (ws_stream.buf.items.len < total) break;
                const ws_cap: usize = if (g_limits.ws_max_size > 0)
                    g_limits.ws_max_size
                else
                    16 * 1024 * 1024;
                if (hdr.payload_len > ws_cap) {
                    h2RemoveWs(conn, result.stream_id);
                    return;
                }
                if (!hdr.masked) {
                    return;
                }
                const payload = ws_stream.buf.items[hdr.header_len..total];
                ws.unmask(payload, hdr.mask_key);
                switch (hdr.opcode) {
                    .text, .binary => {
                        const tick = bridge.wsEvent(
                            ws_stream.handle,
                            @intFromEnum(hdr.opcode),
                            payload,
                            hdr.rsv1,
                            conn.allocator,
                        ) orelse {
                                    return;
                        };
                        if (tick.frames.len > 0) {
                            _ = h2QueueWs(conn, ws_stream, tick.frames);
                            conn.allocator.free(tick.frames);
                        }
                        if (tick.done) {
                                    return;
                        }
                    },
                    .ping => {
                        const pong = ws.frameSize(payload.len);
                        const buf = conn.allocator.alloc(u8, pong) catch {
                                    return;
                        };
                        const frame = ws.writeFrame(buf, .pong, payload) catch {
                            conn.allocator.free(buf);
                                    return;
                        };
                        _ = h2QueueWs(conn, ws_stream, frame);
                        conn.allocator.free(buf);
                    },
                    .close => {
                        const close = ws.frameSize(payload.len);
                        const buf = conn.allocator.alloc(u8, close) catch {
                                    return;
                        };
                        const frame = ws.writeFrame(buf, .close, payload) catch {
                            conn.allocator.free(buf);
                                    return;
                        };
                        _ = h2QueueWs(conn, ws_stream, frame);
                        conn.allocator.free(buf);
                            return;
                    },
                    else => {},
                }
                const rest = ws_stream.buf.items.len - total;
                std.mem.copyForwards(u8, ws_stream.buf.items[0..rest], ws_stream.buf.items[total..]);
                ws_stream.buf.shrinkRetainingCapacity(rest);
            },
        }
    }
}

fn h2DrainWs(conn: *Connection) bool {
    const map = conn.h2_ws_streams orelse return false;
    var wrote = false;
    var to_remove: std.ArrayList(u31) = .empty;
    defer to_remove.deinit(conn.allocator);
    var it = map.valueIterator();
    while (it.next()) |ws_ptr| {
        const ws_stream = ws_ptr.*;
        const tick = bridge.wsDrain(ws_stream.handle, conn.allocator) orelse {
            to_remove.append(conn.allocator, ws_stream.id) catch {};
            continue;
        };
        if (tick.frames.len > 0) {
            if (h2QueueWs(conn, ws_stream, tick.frames)) wrote = true;
            conn.allocator.free(tick.frames);
        }
        if (tick.done) {
            to_remove.append(conn.allocator, ws_stream.id) catch {};
        }
    }
    for (to_remove.items) |id| h2RemoveWs(conn, id);
    return wrote;
}

fn h2StartStream(loop: *eventloop.Loop, conn: *Connection, result: h2.FrameResult) void {
    const headers = result.headers orelse return;
    var scheme: []const u8 = "https";
    var method: []const u8 = "";
    var path: []const u8 = "/";
    var is_connect = false;
    var is_ws_protocol = false;
    for (headers.items) |hdr| {
        if (std.mem.eql(u8, hdr.name, ":method")) {
            method = hdr.value;
            if (std.ascii.eqlIgnoreCase(hdr.value, "CONNECT")) is_connect = true;
        }
        if (std.mem.eql(u8, hdr.name, ":path")) path = hdr.value;
        if (std.mem.eql(u8, hdr.name, ":scheme")) scheme = hdr.value;
        if (std.mem.eql(u8, hdr.name, ":protocol") and
            std.ascii.eqlIgnoreCase(hdr.value, "websocket")) is_ws_protocol = true;
    }
    if (is_connect and is_ws_protocol) {
        h2StartWebSocket(loop, conn, result);
        return;
    }

    const start = bridge.http2DispatchStart(
        result.stream_id,
        headers.items,
        scheme,
        method,
        path,
        null,
        !result.end_stream,
        conn.allocator,
    ) orelse {
        // Dispatch start failed: refuse just this stream.
        if (conn.h2_conn) |h2c| {
            const rst = h2c.buildRstStream(result.stream_id, h2.HTTP2_ERROR_PROTOCOL_ERROR) catch return;
            _ = connWrite(conn, rst);
            conn.allocator.free(rst);
        }
        return;
    };

    const map = h2Map(conn) catch {
        if (!start.done) _ = bridge.httpDispatchAbort(start.handle);
        if (start.chunks.len > 0) conn.allocator.free(start.chunks);
        return;
    };
    const st = conn.allocator.create(H2Stream) catch {
        if (!start.done) _ = bridge.httpDispatchAbort(start.handle);
        if (start.chunks.len > 0) conn.allocator.free(start.chunks);
        return;
    };
    const tc = conn.allocator.create(h2_response.Transcoder) catch {
        conn.allocator.destroy(st);
        if (!start.done) _ = bridge.httpDispatchAbort(start.handle);
        if (start.chunks.len > 0) conn.allocator.free(start.chunks);
        return;
    };
    tc.* = h2_response.Transcoder.init(
        conn.allocator,
        result.stream_id,
        conn.h2_conn.?.settings.max_frame_size,
        conn.h2_conn.?.peer_initial_window,
        &conn.h2_conn.?.send_conn_window,
    );
    st.* = .{
        .id = result.stream_id,
        .handle = start.handle,
        .tc = tc,
        .active = !start.done,
        .request_start_ns = if (g_obs.access_log or g_obs.latency_histogram) monoNs() else 0,
    };
    map.put(result.stream_id, st) catch {
        tc.deinit();
        conn.allocator.destroy(tc);
        conn.allocator.destroy(st);
        if (!start.done) _ = bridge.httpDispatchAbort(start.handle);
        if (start.chunks.len > 0) conn.allocator.free(start.chunks);
        return;
    };

    _ = g_total_requests.fetchAdd(1, .seq_cst);
    _ = g_in_flight.fetchAdd(1, .seq_cst);
    if (g_limits.max_requests_per_worker > 0 and
        g_total_requests.load(.seq_cst) >= g_limits.max_requests_per_worker)
    {
        g_draining.store(true, .seq_cst);
    }

    var ok = true;
    if (start.chunks.len > 0) {
        ok = h2TranscodeStream(conn, st, start.chunks, start.done);
        conn.allocator.free(start.chunks);
    } else if (start.done) {
        // No response and no task left: nothing to send.
        ok = false;
    }
    if (!ok or (!st.active and st.tc.isDone())) {
        h2RemoveStream(conn, result.stream_id, false);
        return;
    }
    if (st.active or conn.write_pos < conn.write_buf.len) {
        loop.modify(conn.fd, @ptrCast(conn), false, true) catch {};
    }
}

fn h2PushData(conn: *Connection, result: h2.FrameResult) void {
    const data_chunk = result.data orelse return;
    if (conn.h2_ws_streams) |ws_map| {
        if (ws_map.contains(result.stream_id)) {
            h2WsPushData(conn, result);
            return;
        }
    }
    const map = conn.h2_streams orelse return;
    const st = map.get(result.stream_id) orelse return;
    if (st.handle == 0) return;
    const tick = bridge.http2DispatchPushBody(
        st.handle,
        data_chunk,
        !result.end_stream,
        conn.allocator,
    ) orelse {
        h2RemoveStream(conn, result.stream_id, true);
        return;
    };
    var ok = true;
    if (tick.chunks.len > 0 or tick.done) {
        ok = h2TranscodeStream(conn, st, tick.chunks, tick.done);
    }
    if (tick.chunks.len > 0) conn.allocator.free(tick.chunks);
    if (!ok) {
        h2RemoveStream(conn, result.stream_id, false);
        return;
    }
    if (!st.active and st.tc.isDone()) {
        h2RemoveStream(conn, result.stream_id, false);
    }
}

fn h2AnyActive(conn: *Connection) bool {
    const map = conn.h2_streams orelse return false;
    var it = map.valueIterator();
    while (it.next()) |st| if (st.*.active) return true;
    return false;
}

fn h2AnyBlocked(conn: *Connection) bool {
    const map = conn.h2_streams orelse return false;
    var it = map.valueIterator();
    while (it.next()) |st| {
        if (!st.*.active and !st.*.tc.isDone()) return true;
    }
    return false;
}

/// Drain every active stream's dispatcher and transcode whatever it produced.
/// Returns true when bytes were appended to `conn.write_buf`.
fn h2DrainStreams(conn: *Connection) bool {
    const map = conn.h2_streams orelse return false;
    var wrote = false;
    var to_remove: std.ArrayList(u31) = .empty;
    defer to_remove.deinit(conn.allocator);

    var it = map.valueIterator();
    while (it.next()) |stp| {
        const st = stp.*;
        if (st.active and st.handle != 0) {
            const maybe = bridge.http2DispatchDrain(st.handle, conn.allocator);
            if (maybe) |tick| {
                var ok = true;
                if (tick.chunks.len > 0 or tick.done) {
                    ok = h2TranscodeStream(conn, st, tick.chunks, tick.done);
                }
                if (tick.chunks.len > 0) conn.allocator.free(tick.chunks);
                if (tick.chunks.len > 0 or tick.done) wrote = true;
                if (!ok) {
                    to_remove.append(conn.allocator, st.id) catch {};
                    continue;
                }
            } else {
                to_remove.append(conn.allocator, st.id) catch {};
                continue;
            }
        }
        // Resume a stream whose body was held behind the peer's window.
        if (!st.active and !st.tc.isDone()) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(conn.allocator);
            st.tc.pumpInto(&out) catch {
                to_remove.append(conn.allocator, st.id) catch {};
                continue;
            };
            if (out.items.len > 0) {
                if (!appendWriteBuf(conn, out.items)) {
                    to_remove.append(conn.allocator, st.id) catch {};
                    continue;
                }
                wrote = true;
            }
        }
        if (!st.active and st.tc.isDone()) {
            to_remove.append(conn.allocator, st.id) catch {};
        }
    }
    for (to_remove.items) |id| h2RemoveStream(conn, id, false);
    return wrote;
}

fn initHttp2Conn(loop: *eventloop.Loop, conn: *Connection) void {
    if (conn.h2_conn == null) {
        conn.h2_conn = conn.allocator.create(h2.Connection) catch {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        conn.h2_conn.?.* = h2.Connection.init(conn.allocator);
    }
    conn.state = .http2;
    conn.armTimer(g_timeouts.header_secs);
    loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
        loop.remove(conn.fd);
        conn.destroy();
    };
}

fn acceptHttp2Upgrade(loop: *eventloop.Loop, conn: *Connection, h2_settings: []const u8) void {
    _ = h2_settings;
    initHttp2Conn(loop, conn);
    const switch_proto = "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n";
    var written: usize = 0;
    while (written < switch_proto.len) {
        const r = connWrite(conn, switch_proto[written..]);
        if (r.status != .ok) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        written += r.n;
    }
    conn.state = .http2;
    loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
        loop.remove(conn.fd);
        conn.destroy();
    };
}

// Append `bytes` to conn.write_buf (a heap buffer owned by conn.allocator),
// growing it in place. Handles the empty-buffer case. Returns false on OOM.
fn appendWriteBuf(conn: *Connection, bytes: []const u8) bool {
    if (bytes.len == 0) return true;
    if (conn.write_buf.len == 0) {
        conn.write_buf = conn.allocator.dupe(u8, bytes) catch return false;
    } else {
        const old = conn.write_buf.len;
        const grown = conn.allocator.realloc(conn.write_buf, old + bytes.len) catch return false;
        conn.write_buf = grown;
        @memcpy(conn.write_buf[old..], bytes);
    }
    return true;
}

// Feed HTTP/1.1 response bytes produced by the dispatcher into the connection's
// per-stream HTTP/2 transcoder, appending the resulting HEADERS/DATA frames to
// write_buf. `done` finalises the stream (emits END_STREAM). Returns false on
// any error (caller tears the connection down).
fn h2Transcode(conn: *Connection, h1_bytes: []const u8, done: bool) bool {
    const tc = conn.h2_resp orelse return false;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(conn.allocator);
    tc.feed(h1_bytes, &out) catch return false;
    if (done) tc.finish(&out) catch return false;
    return appendWriteBuf(conn, out.items);
}

// Resume sending response body that was held behind the flow-control window,
// after a WINDOW_UPDATE grew it. Appends any newly-unblocked frames to
// write_buf. Returns false on error (caller tears down).
fn h2PumpResume(conn: *Connection) bool {
    const tc = conn.h2_resp orelse return true;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(conn.allocator);
    tc.pumpInto(&out) catch return false;
    return appendWriteBuf(conn, out.items);
}

fn doReadHttp2(loop: *eventloop.Loop, conn: *Connection) void {
    const h2c = conn.h2_conn orelse {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    conn.ensureBuffer() catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    const data = conn.read_buf.?.data;

    const r = connRead(conn, data[conn.read_total..]);
    switch (r.status) {
        .ok => {},
        .would_block, .want_read => {
            // v1.14: with h2 prior knowledge the preface may already be in
            // the user buffer. Process it instead of returning just because
            // the socket has nothing new.
            if (conn.read_total == 0) {
                if (conn.ssl != null) epollWantRead(loop, conn);
                return;
            }
        },
        .want_write => {
            loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                loop.remove(conn.fd);
                conn.destroy();
            };
            return;
        },
        .closed, .fatal => {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        },
    }
    conn.read_total += r.n;

    if (!h2c.preface_received) {
        _ = h2c.expectPreface(data[0..conn.read_total]) catch |err| {
            // Not enough bytes yet → wait for the rest of the 24-byte magic
            // instead of tearing down a slow client.
            if (err == error.IncompleteFrame) return;
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        // Server connection preface (RFC 7540 §3.5): the first frame we send
        // MUST be our own SETTINGS frame, not an ACK. (The ACK for the client's
        // SETTINGS goes out below when that frame arrives.) Sending an ACK here
        // — before any peer SETTINGS exists — is a protocol error that strict
        // clients (nghttp2 / the `h2` library) reject.
        _ = connWrite(conn, &h2.HTTP2_SETTINGS_CONNECT);
        // Consume the preface bytes from the buffer. The client's initial
        // SETTINGS frame usually arrives in the same segment right after the
        // magic; leaving the magic in the buffer made the frame loop parse it
        // as a (garbage) frame. Shift it out and fall through to process any
        // frames that followed.
        const consumed = h2.HTTP2_MAGIC.len;
        const leftover = conn.read_total - consumed;
        if (leftover > 0) {
            std.mem.copyForwards(u8, data[0..leftover], data[consumed..conn.read_total]);
        }
        conn.read_total = leftover;
        if (conn.read_total == 0) return;
    }

    var processed: usize = 0;
    while (processed < conn.read_total) {
        const remaining = data[processed..conn.read_total];
        const maybe = h2c.processFrame(remaining) catch |err| {
            // A partial frame at the buffer tail — keep it and wait for more
            // bytes (IncompleteFrame is not a protocol error).
            if (err == error.IncompleteFrame) break;
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        // We have a complete frame; advance past it regardless of whether the
        // handler produced a result. WINDOW_UPDATE / PRIORITY / an in-progress
        // CONTINUATION / unknown frame types legitimately return null and must
        // NOT stop the loop or leave the frame unconsumed (the old `orelse
        // break` did exactly that, stalling any frame that followed them).
        const frame = h2.Frame.parse(remaining).?;
        const frame_size = 9 + @as(usize, frame.length);

        if (maybe) |result| {
            if (result.settings_ack) {
            const ack = h2c.buildSettingsAck();
            _ = connWrite(conn, ack);
        }
        if (result.ping) |ping_data| {
            var ack_frame = conn.allocator.alloc(u8, 17) catch {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            ack_frame[0] = 0;
            ack_frame[1] = 0;
            ack_frame[2] = 8;
            ack_frame[3] = h2.HTTP2_FRAME_TYPE_PING;
            ack_frame[4] = h2.HTTP2_FLAG_ACK;
            @memcpy(ack_frame[5..13], ping_data);
            _ = connWrite(conn, ack_frame);
            conn.allocator.free(ack_frame);
        }
        if (result.need_window_update and result.data_consumed > 0) {
            // Replenish both the stream and the connection (stream 0) windows
            // by exactly what we just consumed, so the peer can keep sending.
            const inc: u31 = @intCast(result.data_consumed);
            const wu_stream = h2c.buildWindowUpdate(result.stream_id, inc) catch {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            _ = connWrite(conn, wu_stream);
            conn.allocator.free(wu_stream);
            const wu_conn = h2c.buildWindowUpdate(0, inc) catch {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            _ = connWrite(conn, wu_conn);
            conn.allocator.free(wu_conn);
        }
        if (result.rst_stream != 0) {
            // e.g. REFUSED_STREAM when over the concurrency cap. Send the
            // RST and skip dispatch (this result carries no headers).
            const rst = h2c.buildRstStream(result.rst_stream, result.rst_error) catch {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            _ = connWrite(conn, rst);
            conn.allocator.free(rst);
        }
        if (result.headers != null) {
            var hdrs = result.headers.?;
            defer hdrs.deinit(conn.allocator);
            h2StartStream(loop, conn, result);
        }
        if (result.data != null) {
            h2PushData(conn, result);
        }
        if (result.window_update) {
            if (result.wu_stream != 0) {
                if (conn.h2_streams) |map| {
                    if (map.get(result.wu_stream)) |st| {
                        st.tc.addStreamWindow(result.wu_increment);
                    }
                }
                if (conn.h2_ws_streams) |ws_map| {
                    if (ws_map.get(result.wu_stream)) |ws_stream| {
                        ws_stream.send_window += @intCast(result.wu_increment);
                        _ = h2FlushWs(conn, ws_stream);
                    }
                }
            } else {
                _ = h2FlushAllWs(conn);
            }
            _ = h2DrainStreams(conn);
        }
        if (result.stream_closed > 0) {
            h2RemoveStream(conn, result.stream_closed, true);
            h2RemoveWs(conn, result.stream_closed);
        }
        if (result.rst_stream != 0) {
            h2RemoveStream(conn, result.rst_stream, true);
            h2RemoveWs(conn, result.rst_stream);
        }
        if (result.goaway) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        } // end: if (maybe) |result|
        processed += frame_size;
    }
    if (processed < conn.read_total) {
        const leftover = conn.read_total - processed;
        std.mem.copyForwards(u8, data[0..leftover], data[processed..conn.read_total]);
        conn.read_total = leftover;
    } else {
        conn.read_total = 0;
    }

    // v1.15: new HEADERS / DATA / WINDOW_UPDATE may have started or advanced
    // streams. Flush their frames and let doWrite park on read when the
    // remaining work is waiting on the asyncio pump or flow control.
    if (h2AnyActive(conn) or h2AnyWs(conn) or conn.write_pos < conn.write_buf.len) {
        loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        doWrite(loop, conn);
    }
}

fn epollWantRead(loop: *eventloop.Loop, conn: *Connection) void {
    loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
        loop.remove(conn.fd);
        conn.destroy();
    };
}

fn epollWantWrite(loop: *eventloop.Loop, conn: *Connection) void {
    loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
        loop.remove(conn.fd);
        conn.destroy();
    };
}

fn doRead(loop: *eventloop.Loop, conn: *Connection) void {
    conn.ensureBuffer() catch {
        // For WS we don't have a clean status path — just close.
        if (conn.data == .websocket) {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        }
        sendStatus(loop, conn, 503, "Service Unavailable");
        return;
    };

    switch (conn.data) {
        .http => doReadHttp(loop, conn),
        .websocket => doReadWs(loop, conn),
    }
}

fn doReadHttp(loop: *eventloop.Loop, conn: *Connection) void {
    // v1.4: when the connection is mid-body-streaming, route reads
    // to the push-more-body path instead of trying to re-parse
    // headers. Headers + status are already in flight on the Python
    // side; we just feed it more bytes.
    if (conn.body_streaming) {
        if (conn.parsed.?.is_chunked) {
            return streamReceiveMoreChunked(loop, conn);
        }
        return streamReceiveMore(loop, conn);
    }
    var data = conn.read_buf.?.data;

    while (true) {
        const remaining = data[conn.read_total..];
        if (remaining.len == 0) {
            // Buffer full and we still don't have a complete head. If we're
            // on the small buffer, upgrade to the large one and keep going;
            // otherwise the headers genuinely don't fit (431).
            if (conn.parsed == null and data.len < pool_mod.LARGE_DATA_SIZE) {
                conn.upgradeBuffer() catch {
                    sendStatus(loop, conn, 503, "Service Unavailable");
                    return;
                };
                data = conn.read_buf.?.data;
                continue;
            }
            // v1.14: a chunked body that fills the buffer streams out
            // through the same ASGI path as Content-Length bodies. Before
            // this, the wire bytes filled the buffer and the connection
            // got a bogus 431 (or, later, a deadlock).
            if (conn.parsed != null and conn.parsed.?.is_chunked and conn.chunk_decoded > 0) {
                return dispatchChunkedStreaming(loop, conn);
            }
            sendStatus(loop, conn, 431, "Request Header Fields Too Large");
            return;
        }

        const r = connRead(conn, remaining);
        switch (r.status) {
            .ok => {},
            .would_block, .want_read => {
                if (conn.ssl != null) epollWantRead(loop, conn);
                return;
            },
            .want_write => {
                epollWantWrite(loop, conn);
                return;
            },
            .closed, .fatal => {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            },
        }
        conn.read_total += r.n;
        // v1.14: HTTP/2 prior knowledge (RFC 7540 §3.4) — accept the
        // connection preface without the h2c Upgrade dance when enabled.
        if (conn.parsed == null and g_limits.h2_prior_knowledge and
            conn.read_total >= 24 and
            std.mem.startsWith(u8, data[0..conn.read_total], "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"))
        {
            initHttp2Conn(loop, conn);
            doReadHttp2(loop, conn);
            return;
        }
        // v1.14: body timeout is an inactivity timer by default. Re-arm on
        // every successful read so a slow but progressing 2 MB upload is
        // not killed at the 30 s mark (uvicorn has no total body timeout).
        if (g_limits.inactivity_timeouts and conn.parsed != null) {
            conn.armTimer(g_timeouts.body_secs);
        }

        // v1.4 explicit head-bytes cap. The implicit ceiling is the
        // pool buffer size (~16 KiB small / 64 KiB large); this lets
        // operators tighten that further. Fires before we even try
        // to parse, so malicious clients sending header-storms get
        // dropped without waiting for the parser.
        if (conn.parsed == null and g_limits.max_request_head_bytes > 0 and
            conn.read_total > g_limits.max_request_head_bytes)
        {
            sendStatus(loop, conn, 431, "Request Header Fields Too Large");
            return;
        }

        if (conn.parsed == null) {
            if (http.parse(data[0..conn.read_total], &conn.read_buf.?.headers)) |req| {
                // v1.4 414 URI Too Long. Cheaper to check here (post-parse)
                // than mid-parse — the request line was already isolated.
                if (g_limits.max_request_uri > 0 and req.target().len > g_limits.max_request_uri) {
                    sendStatus(loop, conn, 414, "URI Too Long");
                    return;
                }
                conn.parsed = req;
                conn.body_offset = req.body_offset;
                if (req.is_chunked) {
                    conn.chunk_state = http.ChunkState.init();
                    conn.chunk_consumed = 0;
                    conn.chunk_decoded = 0;
                } else {
                    conn.body_len = req.content_length orelse 0;
                    if (g_limits.max_request_body > 0 and conn.body_len > g_limits.max_request_body) {
                        sendStatus(loop, conn, 413, "Content Too Large");
                        return;
                    }
                    if (conn.body_offset + conn.body_len > data.len) {
                        // The declared body doesn't fit the current buffer.
                        // v1.4 changes default behaviour: if the body
                        // exceeds the LARGE_DATA_SIZE buffer ceiling,
                        // engage streaming dispatch instead of 413'ing.
                        // Apps see chunked `more_body=True` events and
                        // RAM stays bounded by the dispatcher's
                        // backpressure threshold (64 KiB), not the
                        // declared body length.
                        if (data.len < pool_mod.LARGE_DATA_SIZE and
                            conn.body_offset + conn.body_len <= pool_mod.LARGE_DATA_SIZE)
                        {
                            // Body fits in the large buffer — upgrade
                            // and continue buffering as before.
                            conn.parsed = null;
                            conn.upgradeBuffer() catch {
                                sendStatus(loop, conn, 503, "Service Unavailable");
                                return;
                            };
                            data = conn.read_buf.?.data;
                            const reparsed = http.parse(data[0..conn.read_total], &conn.read_buf.?.headers) catch {
                                sendStatus(loop, conn, 400, "Bad Request");
                                return;
                            };
                            conn.parsed = reparsed;
                            conn.body_offset = reparsed.body_offset;
                            conn.body_len = reparsed.content_length orelse 0;
                        }
                        // else: body too big for any buffer → fall
                        // through to dispatch below. The streaming path
                        // engages because `read_total - body_offset <
                        // body_len` will be true.
                    }
                }
                // Honour `Expect: 100-continue` by writing the interim
                // response immediately so the client sends the body. We do
                // this *after* the body-size cap check so we never invite
                // the client to send a body we won't accept.
                if (wantsExpectContinue(req)) {
                    if (!sendContinue(conn)) {
                        loop.remove(conn.fd);
                        conn.destroy();
                        return;
                    }
                }
                // Headers parsed: switch from header_timeout to body_timeout.
                // If the body is already complete in this iteration, dispatch
                // will arm write_timeout and overwrite this — harmless.
                conn.armTimer(g_timeouts.body_secs);

                // v1.9: HTTP/2 cleartext (h2c) upgrade detection.
                // RFC 7540 Section 3.4: client sends an HTTP/1.1 request with
                // "Upgrade: h2c" + "HTTP2-Settings" headers. We respond with
                // "101 Switching Protocols" then switch to HTTP/2 mode.
                if (req.version_minor >= 1) {
                    const upgrade = req.header("upgrade") orelse "";
                    const h2_settings = req.header("http2-settings") orelse "";
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, upgrade, " \t"), "h2c") and h2_settings.len > 0) {
                        return acceptHttp2Upgrade(loop, conn, h2_settings);
                    }
                }
            } else |err| switch (err) {
                error.Incomplete => continue,
                // v1.12: a field-count overflow is 431, not 400 — it is
                // the same condition as the byte ceiling at line 3942,
                // just tripped inside the parser, and RFC 6585 §5 covers
                // both. Everything else here is genuinely malformed.
                error.TooManyHeaders => {
                    sendStatus(loop, conn, 431, "Request Header Fields Too Large");
                    return;
                },
                else => {
                    std.log.warn("parse failed: {s}", .{@errorName(err)});
                    sendStatus(loop, conn, 400, "Bad Request");
                    return;
                },
            }
        }

        // Body phase. Two paths: chunked Transfer-Encoding decodes in place,
        // Content-Length just waits for `body_len` more bytes.
        if (conn.parsed.?.is_chunked) {
            const body_buf = data[conn.body_offset..];
            const body_buf_len = conn.read_total - conn.body_offset;
            switch (http.decodeChunkedInPlace(
                body_buf,
                body_buf_len,
                &conn.chunk_state,
                &conn.chunk_consumed,
                &conn.chunk_decoded,
            )) {
                .needs_more => {
                    // For chunked we can't know the final size up-front;
                    // bound the in-progress decoded length against the cap
                    // so a slow drip-stream can't exceed our budget.
                    if (g_limits.max_request_body > 0 and conn.chunk_decoded > g_limits.max_request_body) {
                        sendStatus(loop, conn, 413, "Content Too Large");
                        return;
                    }
                    continue;
                },
                .done => {
                    conn.body_len = conn.chunk_decoded;
                    if (g_limits.max_request_body > 0 and conn.body_len > g_limits.max_request_body) {
                        sendStatus(loop, conn, 413, "Content Too Large");
                        return;
                    }
                    dispatch(loop, conn);
                    return;
                },
                .invalid => {
                    std.log.warn("chunked decode failed", .{});
                    sendStatus(loop, conn, 400, "Bad Request");
                    return;
                },
            }
        } else {
            if (conn.read_total >= conn.body_offset + conn.body_len) {
                // Whole body buffered → fully-buffered dispatch.
                dispatch(loop, conn);
                return;
            }
            // v1.4: if the body won't fit the buffer, stream it.
            // We engage streaming as soon as we know the buffer is
            // smaller than the declared body — that's the only case
            // the buffered path can't handle.
            if (conn.body_offset + conn.body_len > data.len) {
                dispatchStreaming(loop, conn);
                return;
            }
            // else: loop and read more
        }
    }
}

fn dispatch(loop: *eventloop.Loop, conn: *Connection) void {
    const body_end = conn.body_offset + conn.body_len;
    dispatchWithBody(loop, conn, false, conn.body_offset, body_end);
}

/// v1.4 body-streaming entry point. Called from `doReadHttp` when the
/// declared `Content-Length` doesn't fit the read buffer. Passes the
/// bytes received so far + `more_body=true`; subsequent reads on this
/// connection push more chunks via `streamReceiveMore`.
fn dispatchStreaming(loop: *eventloop.Loop, conn: *Connection) void {
    conn.body_streaming = true;
    conn.body_streaming_consumed = conn.read_total - conn.body_offset;
    const body_end = conn.read_total;
    // The bytes handed to Python above are copied into a PyBytes inside
    // httpDispatchStart, so the buffer is free to accept new body bytes.
    // Resetting here is what keeps `streamReceiveMore` from re-pushing the
    // request head (v1.14).
    conn.read_total = 0;
    dispatchWithBody(loop, conn, true, conn.body_offset, body_end);
}

/// v1.14 chunked-streaming entry point. `chunk_decoded` bytes of the body
/// have been decoded in place at `data[body_offset..]`; the unconsumed wire
/// tail (framing included) follows them. Hand the decoded prefix to Python,
/// stash the tail at its end, and let `streamReceiveMoreChunked` keep
/// decoding as more wire bytes arrive.
fn dispatchChunkedStreaming(loop: *eventloop.Loop, conn: *Connection) void {
    const data = conn.read_buf.?.data;
    const body_start = conn.body_offset;
    const body_end = body_start + conn.chunk_decoded;
    const tail_start = body_start + conn.chunk_consumed;
    const tail_len = conn.read_total - tail_start;
    // decoded <= consumed, so moving the tail up to `body_end` is a
    // forward copy into a region the decoded bytes do not occupy.
    std.mem.copyForwards(u8, data[body_end..][0..tail_len], data[tail_start..conn.read_total]);
    conn.read_total = body_end + tail_len;
    conn.body_offset = body_end;
    conn.body_streaming = true;
    conn.body_streaming_consumed = conn.chunk_decoded;
    conn.chunk_consumed = 0;
    conn.chunk_decoded = 0;
    dispatchWithBody(loop, conn, true, body_start, body_end);
}

/// Push subsequent body bytes into the running ASGI task. Called by
/// the read path while `conn.body_streaming` is true. Reads what's
/// available, calls `bridge.httpDispatchPushBody`, advances
/// `body_streaming_consumed`. When the consumed counter hits the
/// declared `body_len`, sends a final `more_body=False` and clears
/// the streaming flag so the connection can transition to writing
/// (the dispatch task itself drives the response, exactly like the
/// fully-buffered path).
fn streamReceiveMore(loop: *eventloop.Loop, conn: *Connection) void {
    const data = conn.read_buf.?.data;
    // Reuse the buffer head as a scratch landing zone — the bytes
    // we already pushed don't need to stick around. read_total
    // always reflects "bytes currently in the buffer not yet pushed".
    while (true) {
        const remaining_buf = data[conn.read_total..];
        if (remaining_buf.len == 0) {
            // Buffer full of un-pushed bytes — push everything and
            // reset the buffer.
            const chunk = data[0..conn.read_total];
            const expected_more = (conn.body_streaming_consumed + chunk.len) < conn.body_len;
            const tick = bridge.httpDispatchPushBody(conn.dispatch_handle, chunk, expected_more, conn.allocator) orelse {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            conn.body_streaming_consumed += chunk.len;
            conn.read_total = 0;
            // Apply enforced cap.
            if (g_limits.max_request_body > 0 and conn.body_streaming_consumed > g_limits.max_request_body) {
                if (tick.chunks.len > 0) conn.allocator.free(tick.chunks);
                return sendStatus(loop, conn, 413, "Content Too Large");
            }
            // If push produced wire bytes (rare — most apps await
            // full body before sending) hand them to the writer.
            if (tick.chunks.len > 0) {
                if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
                conn.write_buf = tick.chunks;
                conn.write_pos = 0;
                conn.dispatch_active = !tick.done;
                conn.state = .writing;
                conn.body_streaming = false;
                // `tick.chunks` also carries the normal final response once
                // the body is complete; only an early response (body still
                // arriving) forces the connection to close.
                if (expected_more) conn.keep_alive = false;
                conn.body_offset = 0;
                conn.body_len = 0;
                conn.armTimer(g_timeouts.write_secs);
                loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                    return;
                };
                doWrite(loop, conn);
                return;
            }
            // No output yet — keep reading.
            if (!expected_more) {
                // Body fully delivered; switch to writing/stalled.
                conn.body_streaming = false;
                // The read buffer holds nothing past the body, so neutralise
                // the offsets keepAliveReset would otherwise use to compute
                // `leftover` (v1.14: streaming no longer hangs, which is
                // what used to hide this underflow).
                conn.body_offset = 0;
                conn.body_len = 0;
                conn.state = .writing;
                conn.armTimer(g_timeouts.write_secs);
                loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                    return;
                };
                doWrite(loop, conn);
                return;
            }
            continue;
        }

        const r = connRead(conn, remaining_buf);
        switch (r.status) {
            .ok => {
                conn.read_total += r.n;
                if (g_limits.inactivity_timeouts) conn.armTimer(g_timeouts.body_secs);
            },
            .would_block, .want_read => {
                if (conn.ssl != null) epollWantRead(loop, conn);
                return;
            },
            .want_write => {
                epollWantWrite(loop, conn);
                return;
            },
            .closed, .fatal => {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            },
        }

        // Push whatever just arrived plus any leftover.
        const chunk = data[0..conn.read_total];
        const next_consumed = conn.body_streaming_consumed + chunk.len;
        const more_body = next_consumed < conn.body_len;
        const tick = bridge.httpDispatchPushBody(conn.dispatch_handle, chunk, more_body, conn.allocator) orelse {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        conn.body_streaming_consumed = next_consumed;
        conn.read_total = 0;
        if (g_limits.max_request_body > 0 and conn.body_streaming_consumed > g_limits.max_request_body) {
            if (tick.chunks.len > 0) conn.allocator.free(tick.chunks);
            return sendStatus(loop, conn, 413, "Content Too Large");
        }

        if (tick.chunks.len > 0) {
            if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
            conn.write_buf = tick.chunks;
            conn.write_pos = 0;
            conn.dispatch_active = !tick.done;
            conn.state = .writing;
            conn.body_streaming = false;
            // Early response: the unread body leaves the connection dirty.
            if (more_body) conn.keep_alive = false;
            conn.body_offset = 0;
            conn.body_len = 0;
            conn.armTimer(g_timeouts.write_secs);
            loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            doWrite(loop, conn);
            return;
        }

        if (!more_body) {
            conn.body_streaming = false;
            conn.body_offset = 0;
            conn.body_len = 0;
            conn.state = .writing;
            conn.armTimer(g_timeouts.write_secs);
            loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            doWrite(loop, conn);
            return;
        }
        // else: keep reading more chunks.
    }
}

/// v1.14: chunked counterpart of `streamReceiveMore`. The wire framing is
/// decoded in place as bytes arrive; decoded bytes are pushed to the running
/// ASGI task and the unconsumed tail is compacted to the buffer head so a
/// body of any size fits through a fixed-size read buffer.
fn streamReceiveMoreChunked(loop: *eventloop.Loop, conn: *Connection) void {
    const data = conn.read_buf.?.data;

    // `dispatchChunkedStreaming` stashes the unconsumed wire tail at
    // `body_offset`; move it to the front now that Python owns the decoded
    // prefix. This runs on the next read, so the connection is guaranteed
    // alive (unlike immediately after httpDispatchStart).
    if (conn.body_offset > 0) {
        const tail_len = conn.read_total - conn.body_offset;
        std.mem.copyForwards(u8, data[0..tail_len], data[conn.body_offset..conn.read_total]);
        conn.read_total = tail_len;
        conn.body_offset = 0;
    }

    while (true) {
        const result = http.decodeChunkedInPlace(
            data,
            conn.read_total,
            &conn.chunk_state,
            &conn.chunk_consumed,
            &conn.chunk_decoded,
        );
        if (result == .invalid) {
            std.log.warn("chunked stream decode failed", .{});
            sendStatus(loop, conn, 400, "Bad Request");
            return;
        }

        if (conn.chunk_decoded > 0) {
            const chunk = data[0..conn.chunk_decoded];
            const next_consumed = conn.body_streaming_consumed + chunk.len;
            const more_body = result != .done;
            const tick = bridge.httpDispatchPushBody(conn.dispatch_handle, chunk, more_body, conn.allocator) orelse {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            conn.body_streaming_consumed = next_consumed;
            if (g_limits.max_request_body > 0 and
                conn.body_streaming_consumed > g_limits.max_request_body)
            {
                if (tick.chunks.len > 0) conn.allocator.free(tick.chunks);
                return sendStatus(loop, conn, 413, "Content Too Large");
            }
            if (tick.chunks.len > 0) {
                if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
                conn.write_buf = tick.chunks;
                conn.write_pos = 0;
                conn.dispatch_active = !tick.done;
                conn.state = .writing;
                conn.body_streaming = false;
                // Early response while the body is still arriving: the
                // socket cannot be reused for another request.
                if (more_body) conn.keep_alive = false;
                conn.body_offset = 0;
                conn.read_total = 0;
                conn.chunk_consumed = 0;
                conn.chunk_decoded = 0;
                conn.armTimer(g_timeouts.write_secs);
                loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                    return;
                };
                doWrite(loop, conn);
                return;
            }
            if (!more_body) {
                // Drop the decoded prefix, keep any pipelined wire tail.
                const tail_len = conn.read_total - conn.chunk_consumed;
                std.mem.copyForwards(u8, data[0..tail_len], data[conn.chunk_consumed..conn.read_total]);
                conn.read_total = tail_len;
                conn.body_len = conn.body_streaming_consumed;
                conn.body_streaming = false;
                conn.body_offset = 0;
                conn.chunk_consumed = 0;
                conn.chunk_decoded = 0;
                conn.state = .writing;
                conn.armTimer(g_timeouts.write_secs);
                loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                    return;
                };
                doWrite(loop, conn);
                return;
            }
        }

        // Keep the unconsumed wire bytes, drop the decoded prefix.
        const tail_len = conn.read_total - conn.chunk_consumed;
        std.mem.copyForwards(u8, data[0..tail_len], data[conn.chunk_consumed..conn.read_total]);
        conn.read_total = tail_len;
        conn.chunk_consumed = 0;
        conn.chunk_decoded = 0;

        if (result == .done) {
            // The final `0\r\n\r\n` carried no data of its own.
            conn.body_len = conn.body_streaming_consumed;
            conn.body_streaming = false;
            conn.state = .writing;
            conn.armTimer(g_timeouts.write_secs);
            loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            doWrite(loop, conn);
            return;
        }

        const remaining_buf = data[conn.read_total..];
        if (remaining_buf.len == 0) {
            // A chunk header that does not fit the buffer cannot make
            // progress; the declared chunk size is malformed for us.
            sendStatus(loop, conn, 400, "Bad Request");
            return;
        }
        const r = connRead(conn, remaining_buf);
        switch (r.status) {
            .ok => {
                conn.read_total += r.n;
                if (g_limits.inactivity_timeouts) conn.armTimer(g_timeouts.body_secs);
            },
            .would_block, .want_read => {
                if (conn.ssl != null) epollWantRead(loop, conn);
                return;
            },
            .want_write => {
                epollWantWrite(loop, conn);
                return;
            },
            .closed, .fatal => {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            },
        }
    }
}

fn dispatchWithBody(loop: *eventloop.Loop, conn: *Connection, more_body: bool, body_start: usize, body_end: usize) void {
    const req = conn.parsed.?;

    // RFC 7230 §5.4: HTTP/1.1 requests MUST carry a non-empty Host
    // header. A missing or empty value is a 400. HTTP/1.0 has no such
    // requirement (predates virtual hosting). Cheap check here so user
    // apps don't have to defend against malformed requests.
    if (req.version_minor >= 1) {
        const host = req.header("host") orelse {
            return sendStatus(loop, conn, 400, "Bad Request");
        };
        if (std.mem.trim(u8, host, " \t").len == 0) {
            return sendStatus(loop, conn, 400, "Bad Request");
        }
    }

    if (req.isWebSocketUpgrade()) {
        return startWebSocket(loop, conn);
    }

    // Per-request metrics bookkeeping. Cheap atomics; no Python touched.
    _ = g_total_requests.fetchAdd(1, .seq_cst);
    // v1.14: worker recycling — gunicorn's `--max-requests`. Once this
    // worker has served its budget, start draining; the master respawns a
    // fresh worker when `max_requests_per_worker` is set.
    if (g_limits.max_requests_per_worker > 0 and
        g_total_requests.load(.seq_cst) >= g_limits.max_requests_per_worker)
    {
        g_draining.store(true, .seq_cst);
    }
    _ = g_in_flight.fetchAdd(1, .seq_cst);
    conn.request_in_flight = true;
    conn.bytes_sent = 0;
    conn.response_status = 0;
    conn.request_start_ns = if (g_obs.access_log or g_obs.latency_histogram) monoNs() else 0;

    // Approximate request bytes received: header bytes parsed + declared
    // body length. Misses bytes from rejected (413, 400) requests but is
    // good enough for the Prometheus counter.
    _ = g_total_bytes_received.fetchAdd(
        conn.body_offset + conn.body_len,
        .seq_cst,
    );

    // Internal endpoints (only when explicitly opted in).
    if (g_obs.metrics_path) |path| {
        if (std.mem.eql(u8, req.target(), path)) {
            return serveMetrics(loop, conn);
        }
    }
    if (g_obs.health_path) |path| {
        if (std.mem.eql(u8, req.target(), path)) {
            return serveHealth(loop, conn);
        }
    }
    if (g_obs.tracemalloc_path) |path| {
        if (std.mem.eql(u8, req.target(), path)) {
            return serveTracemalloc(loop, conn);
        }
    }
    if (g_obs.dispatch_path) |path| {
        if (std.mem.eql(u8, req.target(), path)) {
            return serveDispatch(loop, conn);
        }
    }
    if (g_obs.drain_path) |path| {
        if (std.mem.eql(u8, req.target(), path)) {
            return serveDrainEndpoint(loop, conn);
        }
    }
    if (g_obs.cors_preflight_allow_all and
        std.mem.eql(u8, req.method(), "OPTIONS") and
        req.header("origin") != null)
    {
        return serveCorsPreflight(loop, conn);
    }
    if (g_obs.favicon_204 and
        std.mem.eql(u8, req.target(), "/favicon.ico") and
        (std.mem.eql(u8, req.method(), "GET") or std.mem.eql(u8, req.method(), "HEAD")))
    {
        return serveFavicon(loop, conn);
    }

    // Per-IP rate limit. Cheap when disabled (single u32 compare). When
    // `proxy_headers` is enabled and the request carries an X-Forwarded-
    // For, we rate-limit by the leftmost forwarded address rather than
    // the TCP peer IP — otherwise every request behind a reverse proxy
    // gets bucketed under the proxy's IP and the limit is meaningless.
    if (g_limits.rate_limit_per_sec > 0) {
        var rl_key: [16]u8 = undefined;
        var rl_have_key = false;
        if (g_obs.proxy_headers and peerMayProxy(conn)) {
            // X-Real-IP (single IP) wins over X-Forwarded-For (chain),
            // matching the Python-side ASGI scope-build precedence.
            if (req.header("x-real-ip")) |xri| {
                if (parseFirstForwardedIp(xri)) |xri_key| {
                    rl_key = xri_key;
                    rl_have_key = true;
                }
            }
            if (!rl_have_key) {
                if (req.header("x-forwarded-for")) |xff| {
                    if (parseFirstForwardedIp(xff)) |xff_key| {
                        rl_key = xff_key;
                        rl_have_key = true;
                    }
                }
            }
        }
        if (!rl_have_key and conn.has_peer_key) {
            rl_key = conn.peer_key;
            rl_have_key = true;
        }
        if (rl_have_key) {
            if (!rateLimitAllow(&rl_key, monoNs())) {
                return sendStatus(loop, conn, 429, "Too Many Requests");
            }
        }
    }

    const data = conn.read_buf.?.data;
    // For fully-buffered requests, body slice is `[body_offset,
    // body_offset+body_len)`. For streaming, only what we've already
    // received: `[body_offset, read_total)`.
    const body = data[body_start..body_end];
    var keep_alive = req.wantsKeepAlive();
    // Recycle the connection once we've served `max_keepalive_requests` on
    // it. Forces this response's `Connection: close` and bypasses the
    // keep-alive reset path. Helps bound CPython arena fragmentation that
    // accumulates over very long-lived connections.
    if (conn.keepalive_request_count + 1 >= g_limits.max_keepalive_requests) {
        keep_alive = false;
    }
    // Wall-clock connection lifetime cap. Stricter than the request-
    // count cap above — bounds RAM held by per-conn state in
    // pathological clients that hold a connection open for hours.
    if (g_limits.max_connection_lifetime_secs > 0) {
        const age_ns = monoNs() - conn.accepted_ns;
        const cap_ns = @as(i64, @intCast(g_limits.max_connection_lifetime_secs)) * std.time.ns_per_s;
        if (age_ns >= cap_ns) keep_alive = false;
    }

    // v1.4: `more_body=true` means the dispatcher should expect
    // subsequent `http_dispatch_push_body` calls — body streaming
    // is engaged. For fully-buffered requests this stays false (the
    // app sees the whole body in one event).
    var client_buf: [64]u8 = undefined;
    const client_host = peerIpString(conn, &client_buf);
    const start = bridge.httpDispatchStart(req, body, more_body, keep_alive, client_host, conn.peer_port, conn.allocator) orelse {
        sendStatus(loop, conn, 500, "Internal Server Error");
        return;
    };

    conn.dispatch_handle = start.handle;
    conn.dispatch_active = !start.done;
    conn.keep_alive = keep_alive;

    if (start.done) {
        // v1.4: app may have emitted `saltare.sendfile` instead of
        // `http.response.body` — Zig opens the file, sendfile(2)s
        // the body straight to the socket without bouncing bytes
        // through Python.
        if (bridge.httpDispatchPopSendfile(start.handle, conn.allocator)) |sf| {
            // v1.12 (macOS): serveSendfile can destroy conn synchronously
            // (404/500 paths go sendStatus→doWrite→destroy when the write
            // completes, as does the success path with `Connection: close`).
            // Capture the allocator first — reading conn.allocator in the
            // defers below would then be use-after-free. Silent on glibc
            // (freed-but-mapped bytes still read back), fatal on Darwin's
            // allocator (EXC_BAD_ACCESS in rawFree).
            const alloc = conn.allocator;
            defer alloc.free(sf.path);
            defer alloc.free(sf.headers_block);
            // We've already taken responsibility for the dispatch
            // task — clear the bridge handle so destroy() doesn't
            // try to abort it.
            conn.dispatch_handle = 0;
            conn.dispatch_active = false;
            if (start.chunks.len > 0) alloc.free(start.chunks);
            return serveSendfile(loop, conn, sf);
        }
    }

    if (start.chunks.len == 0 and start.done) {
        // App returned without producing wire bytes. Python should have
        // synthesized a 500 (chunks empty would be a bug there). Close.
        loop.remove(conn.fd);
        conn.destroy();
        return;
    }

    if (start.chunks.len > 0) {
        if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
        conn.write_buf = start.chunks;
        conn.write_pos = 0;
        // First chunks of a streaming response always begin with the wire
        // status line. Parse it once so the access log + status counters
        // see the right code.
        if (conn.response_status == 0) {
            conn.response_status = parseStatus(start.chunks);
        }
    }

    conn.state = .writing;
    conn.armTimer(g_timeouts.write_secs);

    loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };

    doWrite(loop, conn);
}

/// Validate the WebSocket upgrade request, ask the Python ws_open to start
/// the coroutine, and (if accepted) build the 101 Switching Protocols
/// response. After writing, the connection enters `.websocket` mode.
fn startWebSocket(loop: *eventloop.Loop, conn: *Connection) void {
    const req = conn.parsed.?;

    var client_buf: [64]u8 = undefined;
    const client_host = peerIpString(conn, &client_buf);
    const opened = bridge.wsOpen(req, client_host, conn.peer_port, "1.1", conn.allocator) orelse {
        sendStatus(loop, conn, 500, "Internal Server Error");
        return;
    };
    // v1.12 (macOS): several exits below destroy conn synchronously
    // (reject/400 paths via sendStatus→doWrite, plus explicit destroy
    // on alloc failures). Capture the allocator up front — the defers
    // below run after those destroys, and reading conn.allocator then
    // is use-after-free (silent on glibc, EXC_BAD_ACCESS on Darwin).
    const alloc = conn.allocator;
    // Subprotocol + extensions buffers owned by us; free in every
    // exit branch.
    defer if (opened.subprotocol.len > 0) alloc.free(opened.subprotocol);
    defer if (opened.extensions.len > 0) alloc.free(opened.extensions);
    // v1.7: close_reason is empty in the accept path; defer-free here so
    // the reject-branch's explicit free + this defer never double-up
    // (the reject branch sets reason.len = 0 before returning by freeing
    // and not nulling, but we early-return before this defer runs).
    defer if (opened.close_reason.len > 0) alloc.free(opened.close_reason);

    if (!opened.accepted) {
        // App rejected by closing without accepting.
        // v1.7: map the WebSocket close code (RFC 6455 §7.4 — apps
        // typically use 4xxx Private codes) to a meaningful HTTP status
        // so clients see something better than a flat 403. Channels'
        // AuthMiddleware uses 4003 (Origin reject), 4001 (auth), etc.
        const status_code: u16 = switch (opened.close_code) {
            4001 => 401,
            4002 => 402,
            4003 => 403,
            4004 => 404,
            4008 => 408,
            4029 => 429,
            else => 403,
        };
        const reason_text: []const u8 = switch (status_code) {
            401 => "Unauthorized",
            402 => "Payment Required",
            404 => "Not Found",
            408 => "Request Timeout",
            429 => "Too Many Requests",
            else => "Forbidden",
        };
        if (g_obs.ws_reject_log) {
            // Single write(2) keeps the line atomic. 4 KiB headroom for
            // path + reason — well past any realistic combination.
            var line_buf: [4096]u8 = undefined;
            const line = std.fmt.bufPrint(
                &line_buf,
                "saltare: ws-reject path={s} code={d} reason={s}\n",
                .{ req.target(), opened.close_code, opened.close_reason },
            ) catch line_buf[0..0];
            if (line.len > 0) _ = c.write(2, line.ptr, line.len);
        }
        if (opened.frames.len >= 9 and
            std.mem.startsWith(u8, opened.frames, "HTTP/1.1 "))
        {
            // v1.14 ASGI Denial Response: the app produced a complete
            // HTTP response via `websocket.http.response.*`. Send it as
            // the upgrade rejection instead of a bare 403.
            if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
            conn.write_buf = opened.frames;
            conn.write_pos = 0;
            conn.response_status = parseStatus(opened.frames);
            conn.keep_alive = false;
            conn.state = .writing;
            conn.armTimer(g_timeouts.write_secs);
            loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            };
            doWrite(loop, conn);
            return;
        }
        if (opened.frames.len > 0) conn.allocator.free(opened.frames);
        // close_reason + subprotocol + extensions freed by the defer
        // chain above. Don't free here or we'd double-free at return.
        sendStatus(loop, conn, status_code, reason_text);
        return;
    }

    const client_key = req.header("sec-websocket-key") orelse {
        if (opened.frames.len > 0) conn.allocator.free(opened.frames);
        // Already accepted by Python — make sure it's torn down.
        const final = bridge.wsDisconnect(opened.handle, 1002, conn.allocator);
        if (final.len > 0) conn.allocator.free(final);
        sendStatus(loop, conn, 400, "Bad Request");
        return;
    };
    const trimmed_key = std.mem.trim(u8, client_key, " \t");

    var accept_buf: [28]u8 = undefined;
    const accept = ws.computeAccept(trimmed_key, &accept_buf);

    var resp_buf: [768]u8 = undefined;
    var resp_pos: usize = 0;
    const base = std.fmt.bufPrint(
        resp_buf[resp_pos..],
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n" ++
            "{s}",
        .{ accept, g_server_line },
    ) catch {
        if (opened.frames.len > 0) conn.allocator.free(opened.frames);
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    resp_pos += base.len;
    if (opened.subprotocol.len > 0) {
        const line = std.fmt.bufPrint(
            resp_buf[resp_pos..],
            "Sec-WebSocket-Protocol: {s}\r\n",
            .{opened.subprotocol},
        ) catch {
            if (opened.frames.len > 0) conn.allocator.free(opened.frames);
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        resp_pos += line.len;
    }
    if (opened.extensions.len > 0) {
        const line = std.fmt.bufPrint(
            resp_buf[resp_pos..],
            "Sec-WebSocket-Extensions: {s}\r\n",
            .{opened.extensions},
        ) catch {
            if (opened.frames.len > 0) conn.allocator.free(opened.frames);
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };
        resp_pos += line.len;
    }
    @memcpy(resp_buf[resp_pos..resp_pos + 2], "\r\n");
    resp_pos += 2;
    const resp = resp_buf[0..resp_pos];

    // Concatenate 101 + any frames the app emitted between accept and the
    // first await receive() (e.g. an immediate `websocket.send`).
    const total = resp.len + opened.frames.len;
    const heap = conn.allocator.alloc(u8, total) catch {
        if (opened.frames.len > 0) conn.allocator.free(opened.frames);
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    @memcpy(heap[0..resp.len], resp);
    if (opened.frames.len > 0) {
        @memcpy(heap[resp.len..], opened.frames);
        conn.allocator.free(opened.frames);
    }

    if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
    conn.write_buf = heap;
    conn.write_pos = 0;
    conn.state = .writing;
    conn.data = .{ .websocket = .{
        .handle = opened.handle,
        .frag_opcode = 0,
        .frag_rsv1 = false,
        .frag_buf = null,
        .frag_len = 0,
        .pmd_active = opened.pmd_active,
        .list_next = null,
        .log_path = null,
        .last_activity_ns = 0,
    } };
    // v1.7.1: cache request-target now — `wsAfterWrite` clears
    // `conn.parsed` to reuse the buffer between frames, so the
    // WS-CLOSE log emitted from `destroy` later wouldn't otherwise
    // know which path the connection served. Best-effort: a
    // failed dup just means no path in the close log (still
    // emitted; the brackets carry an empty string).
    if (conn.allocator.dupe(u8, req.target())) |dup| {
        conn.data.websocket.log_path = dup;
    } else |_| {}
    // v1.7.1: count this live WS conn so the main loop knows to keep
    // pumping the asyncio loop for `channel_layer.group_send` etc.
    _ = g_ws_conns.fetchAdd(1, .seq_cst);
    // Link into the per-serve WS list so `drainWsOutbound` can flush this conn.
    conn.data.websocket.list_next = conn.runtime.ws_head;
    conn.runtime.ws_head = conn;
    // v1.7.1: WS-CONNECT access-log line, parity with daphne's
    // `WSCONNECT` event. Emitted after the 101 head is queued so
    // operators can pair connect/close lines in the same log file
    // they already grep for HTTP traffic.
    emitWsAccessLog(conn, "WS-CONNECT", 101, 0);
    // If the app already finished (called close right after accept), close
    // after we drain the frames; otherwise stay alive.
    conn.keep_alive = !opened.done;
    // Replace the HTTP-phase timer with the WebSocket keepalive cadence.
    // `fireExpired`'s WS branch handles ping-or-teardown logic.
    conn.data.websocket.last_activity_ns = monoNs();
    conn.armTimer(g_timeouts.ws_keepalive_secs);

    loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };

    doWrite(loop, conn);
}

fn doWrite(loop: *eventloop.Loop, conn: *Connection) void {
    while (true) {
        // Drain whatever's currently in write_buf.
        while (conn.write_pos < conn.write_buf.len) {
            const remaining = conn.write_buf[conn.write_pos..];
            const r = connWrite(conn, remaining);
            switch (r.status) {
                .ok => {
                    conn.write_pos += r.n;
                    conn.bytes_sent += r.n;
                    _ = g_total_bytes_sent.fetchAdd(r.n, .seq_cst);
                    if (g_limits.inactivity_timeouts and conn.data == .http) {
                        conn.armTimer(g_timeouts.write_secs);
                    }
                },
                .would_block, .want_write => {
                    if (conn.ssl != null) epollWantWrite(loop, conn);
                    return;
                },
                .want_read => {
                    epollWantRead(loop, conn);
                    return;
                },
                .closed, .fatal => {
                    loop.remove(conn.fd);
                    conn.destroy();
                    return;
                },
            }
        }

        if (conn.data == .websocket) {
            wsAfterWrite(loop, conn);
            return;
        }

        // v1.15: HTTP/2 multiplexing. Each connection can have several
        // concurrent dispatches; drain them all and append their frames to
        // the shared write buffer. A stream parked on flow control keeps its
        // transcoder until the peer's WINDOW_UPDATE.
        if (conn.state == .http2) {
            _ = h2DrainStreams(conn);
            _ = h2DrainWs(conn);
            if (conn.write_pos < conn.write_buf.len) continue;
            if (h2AnyActive(conn)) {
                linkStalled(conn);
                loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                };
                return;
            }
            if (h2AnyBlocked(conn)) {
                loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                };
                return;
            }
            if (h2AnyWs(conn)) {
                loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                };
                return;
            }
            // No live streams: keep the connection open for the next one.
            conn.armTimer(g_timeouts.keep_alive_secs);
            loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
                loop.remove(conn.fd);
                conn.destroy();
            };
            return;
        }

        // HTTP path: if a streaming dispatch is still active, pull the next
        // batch of wire bytes the app produced. Loops until the Task either
        // hands us new chunks (and we keep writing), declares itself done
        // (and we move on to keep-alive / close), or stalls (no chunks, not
        // done — kept in .writing state, level-triggered EPOLLOUT will wake
        // us back into doWrite when the kernel sees the socket writable).
        if (!conn.dispatch_active) {
            // HTTP/2: the dispatcher may be done while the transcoder still
            // holds body it couldn't send under the peer's flow-control window.
            // Don't finish the stream yet — park on read to await a
            // WINDOW_UPDATE, whose handler pumps the rest and re-arms write.
            if (conn.state == .http2) {
                if (conn.h2_resp) |tc| {
                    if (tc.blockedOnFlowControl()) {
                        loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
                            loop.remove(conn.fd);
                            conn.destroy();
                        };
                        return;
                    }
                }
            }
            break;
        }

        if (conn.write_buf.len > 0) {
            conn.allocator.free(conn.write_buf);
            conn.write_buf = &.{};
        }
        conn.write_pos = 0;

        // Drain only — the global pump in the main loop is responsible for
        // advancing the asyncio Task. If chunks have been emitted since the
        // last drain, write them.
        const maybe_tick = if (conn.state == .http2)
            bridge.http2DispatchDrain(conn.dispatch_handle, conn.allocator)
        else
            bridge.httpDispatchDrain(conn.dispatch_handle, conn.allocator);

        const tick = maybe_tick orelse {
            loop.remove(conn.fd);
            conn.destroy();
            return;
        };

        if (conn.state == .http2) {
            // HTTP/2: transcode the dispatcher's HTTP/1.1 bytes into DATA
            // frames (and the trailing END_STREAM on `done`). The status line
            // already went out with the HEADERS frame at dispatch start, so we
            // don't re-parse it here.
            const ok = h2Transcode(conn, tick.chunks, tick.done);
            if (tick.chunks.len > 0) conn.allocator.free(tick.chunks);
            if (!ok) {
                loop.remove(conn.fd);
                conn.destroy();
                return;
            }
            conn.dispatch_active = !tick.done;
            if (tick.done) conn.dispatch_handle = 0;
            if (conn.write_pos < conn.write_buf.len) continue; // frames to write
            // The stream is finished only when END_STREAM has gone out, NOT
            // merely when the dispatcher is done — the transcoder may still
            // hold body behind the peer's flow-control window.
            if (conn.h2_resp) |tc| {
                if (tc.isDone()) break;
            }
            // Otherwise fall through to park: want-read catches the peer's
            // WINDOW_UPDATE (flow-control blocked), and linkStalled lets the
            // global pump advance a still-streaming task.
        } else {
            if (tick.chunks.len > 0) {
                conn.write_buf = tick.chunks;
                conn.write_pos = 0;
                conn.dispatch_active = !tick.done;
                // First chunk of the response holds the status line.
                if (conn.response_status == 0) {
                    conn.response_status = parseStatus(tick.chunks);
                }
                continue;
            }

            if (tick.done) {
                conn.dispatch_active = false;
                conn.dispatch_handle = 0;
                break;
            }
        }

        // No chunks, not done: Task is parked on something not driven by
        // socket I/O. Park the connection on the global stalled list and
        // switch off WANT_WRITE so the kernel doesn't fire EPOLLOUT in a
        // tight loop. The main loop's per-iteration global pump will
        // advance the Task; subsequent drains here will harvest its output.
        linkStalled(conn);
        loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
            loop.remove(conn.fd);
            conn.destroy();
        };
        return;
    }

    // write_buf fully drained AND dispatch is no longer active.
    finishRequest(conn);
    if (conn.state == .http2) {
        // HTTP/2 connections stay open in .http2 for the next stream rather
        // than going through the HTTP/1.1 keep-alive reset (which would flip
        // the connection back to .reading and parse subsequent frames as
        // HTTP/1.1). The peer closes the connection when done.
        h2StreamReset(loop, conn);
    } else if (conn.keep_alive) {
        keepAliveReset(loop, conn);
    } else if (headRejected(conn.response_status)) {
        startDiscard(loop, conn);
    } else {
        loop.remove(conn.fd);
        conn.destroy();
    }
}

// Reset per-stream state after an HTTP/2 response is fully flushed, keeping the
// connection in .http2 and re-armed for the next stream's frames. The
// per-stream transcoder was already freed in finishRequest.
fn h2StreamReset(loop: *eventloop.Loop, conn: *Connection) void {
    if (conn.write_buf.len > 0) {
        conn.allocator.free(conn.write_buf);
        conn.write_buf = &.{};
    }
    conn.write_pos = 0;
    conn.dispatch_handle = 0;
    conn.dispatch_active = false;
    conn.response_status = 0;
    conn.request_in_flight = false;
    conn.armTimer(g_timeouts.keep_alive_secs);
    loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
        loop.remove(conn.fd);
        conn.destroy();
    };
}

// ---------------------------------------------------------------------------
// WebSocket frame handling. After a successful upgrade the connection lives
// in `protocol == .websocket`; doRead routes here. Frames are unmasked in
// place, dispatched to the Python coroutine via bridge.wsEvent, and any
// response frames are queued on `write_buf` for doWrite to drain.

fn doReadWs(loop: *eventloop.Loop, conn: *Connection) void {
    // `var`, not `const`: growing the read buffer reallocates, so the slice
    // has to be re-read after an upgrade. Same pattern as doReadHttp.
    var data = conn.read_buf.?.data;

    while (true) {
        // Try to parse a frame from what's already buffered.
        const buf_view = data[0..conn.read_total];
        const parsed = ws.parseHeader(buf_view);

        switch (parsed) {
            .invalid => {
                wsTeardown(loop, conn);
                return;
            },
            .ok => |hdr| {
                if (!hdr.masked) {
                    // RFC 6455: client→server frames MUST be masked.
                    wsTeardown(loop, conn);
                    return;
                }
                if (hdr.rsv1 and !conn.data.websocket.pmd_active) {
                    // RFC 6455 §5.2 / RFC 7692: RSV1 is only legal when
                    // permessage-deflate was negotiated. Otherwise it's a
                    // protocol error — fail the connection rather than hand
                    // the app an undecodable "compressed" frame.
                    wsTeardown(loop, conn);
                    return;
                }
                const total = hdr.header_len + hdr.payload_len;
                if (total > data.len) {
                    // The declared frame does not fit the read buffer.
                    //
                    // v1.12: this branch used to call wsTeardown()
                    // unconditionally, with a comment saying it "will
                    // retry as fragmentation handler if it's the start of a
                    // legit fragmented message" — but it never checked
                    // FIN, so a single unfragmented frame larger than the
                    // 4 KiB small pool buffer was killed mid-flight and
                    // the client saw a TCP reset. Measured threshold:
                    // anything up to ~3000 bytes worked and 4096 failed,
                    // which is SMALL_DATA_SIZE exactly. A 5 KB text frame
                    // is unremarkable in a real application.
                    //
                    // Grow to the large buffer instead, the same way
                    // doReadHttp does when a request head does not fit.
                    // Beyond the large buffer the frame genuinely cannot be
                    // buffered, and we answer 1009 (message too big)
                    // rather than dropping the socket silently. Clients
                    // that need more should fragment, which reassembles
                    // into a heap buffer up to WS_FRAG_MAX (1 MiB).
                    if (data.len < pool_mod.LARGE_DATA_SIZE) {
                        conn.upgradeBuffer() catch {
                            wsTeardown(loop, conn);
                            return;
                        };
                        data = conn.read_buf.?.data;
                        continue;
                    }
                    sendCloseFrame(conn, 1009) catch {};
                    conn.keep_alive = false;
                    flushOutbound(loop, conn);
                    return;
                }
                if (conn.read_total >= total) {
                    const payload = data[hdr.header_len..total];
                    ws.unmask(payload, hdr.mask_key);
                    // Inbound frame counts as activity for the keepalive
                    // gate — including pongs from earlier server pings.
                    conn.data.websocket.last_activity_ns = monoNs();
                    // RFC 6455 §5.4: fragmented messages span multiple
                    // frames. Control frames (opcode ≥ 8) interleave
                    // and aren't allowed to be fragmented.
                    const is_control = (hdr.opcode_raw & 0x08) != 0;
                    if (!is_control) {
                        if (!hdr.fin) {
                            // First or middle fragment.
                            if (handleWsFragment(conn, hdr, payload)) {
                                // Compact and continue.
                            } else {
                                wsTeardown(loop, conn);
                                return;
                            }
                            // Compact and read more.
                            const leftover = conn.read_total - total;
                            if (leftover > 0) {
                                std.mem.copyForwards(u8, data[0..leftover], data[total..total + leftover]);
                            }
                            conn.read_total = leftover;
                            continue;
                        }
                        if (hdr.opcode_raw == 0) {
                            // Final continuation: assemble + deliver.
                            if (!handleWsFragment(conn, hdr, payload)) {
                                wsTeardown(loop, conn);
                                return;
                            }
                            // v1.12: detach the reassembly buffer before
                            // handing it over. wsDeliverToApp can destroy
                            // the connection — a Python-side error routes
                            // through wsTeardown, and destroy() frees
                            // frag_buf — so leaving the pointer in the
                            // struct meant the free() below hit an
                            // already-freed block, and read the allocator
                            // off a Connection that destroy() had itself
                            // freed. Every fragmented message corrupted
                            // the heap: glibc aborted with "double free or
                            // corruption" as little as three 1 KB
                            // fragments. Taking the allocator as a local
                            // and nulling the field first means exactly
                            // one free whichever way the call goes.
                            const frag_alloc = conn.allocator;
                            const frag_buf = conn.data.websocket.frag_buf.?;
                            const assembled_len = conn.data.websocket.frag_len;
                            const assembled_op = conn.data.websocket.frag_opcode;
                            const assembled_rsv1 = conn.data.websocket.frag_rsv1;
                            conn.data.websocket.frag_buf = null;
                            conn.data.websocket.frag_len = 0;
                            conn.data.websocket.frag_opcode = 0;
                            conn.data.websocket.frag_rsv1 = false;
                            // Hand off to wsDeliverToApp; it copies bytes
                            // to the Python side, so freeing after is safe.
                            wsDeliverToApp(loop, conn, assembled_op, frag_buf[0..assembled_len], assembled_rsv1);
                            frag_alloc.free(frag_buf);
                            if (conn.data != .websocket) return;
                            const leftover2 = conn.read_total - total;
                            if (leftover2 > 0) {
                                std.mem.copyForwards(u8, data[0..leftover2], data[total..total + leftover2]);
                            }
                            conn.read_total = leftover2;
                            if (conn.state == .writing) return;
                            continue;
                        }
                        // Single-frame text/binary (FIN=1, opcode 1|2).
                    }
                    handleWsFrame(loop, conn, hdr, payload);
                    if (conn.data != .websocket) return;

                    // Compact: shift any bytes past this frame to the start.
                    const leftover = conn.read_total - total;
                    if (leftover > 0) {
                        var i: usize = 0;
                        while (i < leftover) : (i += 1) {
                            data[i] = data[total + i];
                        }
                    }
                    conn.read_total = leftover;

                    // If handling produced output, flushOutbound will have
                    // flipped state to .writing — bail out and let epoll
                    // wake us up when the socket is writable.
                    if (conn.state == .writing) return;
                    continue;
                }
                // Need more bytes — fall through to read.
            },
            .needs_more => {},
        }

        const remaining = data[conn.read_total..];
        if (remaining.len == 0) {
            // Buffer full and the frame is still incomplete.
            //
            // v1.12: this used to tear the connection down immediately,
            // which meant no single unfragmented WebSocket message could
            // exceed the 4 KiB small pool buffer — a 5 KB text frame was
            // killed mid-flight, and the client saw a TCP reset. The HTTP
            // path has always handled the identical situation by growing
            // to the large buffer (see doReadHttp), so this now does the
            // same. A client that needs more than the large buffer can
            // fragment, which reassembles into a heap buffer up to the
            // 1 MiB WS_FRAG_MAX.
            if (data.len < pool_mod.LARGE_DATA_SIZE) {
                conn.upgradeBuffer() catch {
                    wsTeardown(loop, conn);
                    return;
                };
                // Re-read: upgradeBuffer reallocates, so `data` still
                // points into the released small buffer.
                data = conn.read_buf.?.data;
                continue;
            }
            // Already at the large buffer and still not enough. Tell the
            // peer *why* rather than dropping the socket: 1009 is
            // "message too big" and is the code a client can act on.
            sendCloseFrame(conn, 1009) catch {};
            conn.keep_alive = false;
            flushOutbound(loop, conn);
            return;
        }
        const r = connRead(conn, remaining);
        switch (r.status) {
            .ok => conn.read_total += r.n,
            .would_block, .want_read => {
                if (conn.ssl != null) epollWantRead(loop, conn);
                return;
            },
            .want_write => {
                epollWantWrite(loop, conn);
                return;
            },
            .closed, .fatal => {
                wsTeardown(loop, conn);
                return;
            },
        }
    }
}

/// RFC 6455 §5.4 fragmentation reassembly. Returns false on protocol
/// violation (continuation without start, oversize, etc.) — caller
/// tears down the connection. Successful return appends `payload` to
/// the per-conn fragment buffer and tracks the original opcode.
fn handleWsFragment(conn: *Connection, hdr: ws.Header, payload: []u8) bool {
    const WS_FRAG_MAX: usize = if (g_limits.ws_max_size > 0)
        g_limits.ws_max_size
    else
        16 * 1024 * 1024;
    if (hdr.opcode_raw == 0) {
        // Continuation frame — must follow a start.
        if (conn.data.websocket.frag_buf == null) return false;
    } else if (hdr.opcode_raw == 1 or hdr.opcode_raw == 2) {
        // Start of a new fragmented message — must NOT follow another
        // unfinished start.
        if (conn.data.websocket.frag_buf != null) return false;
        const buf = conn.allocator.alloc(u8, @max(payload.len, 4096)) catch return false;
        conn.data.websocket.frag_buf = buf;
        conn.data.websocket.frag_len = 0;
        conn.data.websocket.frag_opcode = hdr.opcode_raw;
        conn.data.websocket.frag_rsv1 = hdr.rsv1;
    } else {
        return false;
    }
    const new_len = conn.data.websocket.frag_len + payload.len;
    if (new_len > WS_FRAG_MAX) return false;
    var buf = conn.data.websocket.frag_buf.?;
    if (new_len > buf.len) {
        const grown = conn.allocator.realloc(buf, @min(WS_FRAG_MAX, new_len * 2)) catch return false;
        conn.data.websocket.frag_buf = grown;
        buf = grown;
    }
    @memcpy(buf[conn.data.websocket.frag_len .. conn.data.websocket.frag_len + payload.len], payload);
    conn.data.websocket.frag_len = new_len;
    return true;
}

// RFC 6455 §7.4.1: close codes a peer is allowed to send. 1004/1005/1006/1015
// are reserved and never appear on the wire; <1000 and the 1012-2999 range are
// not valid from a peer either.
fn validCloseCode(code: u16) bool {
    return switch (code) {
        1000, 1001, 1002, 1003, 1007, 1008, 1009, 1010, 1011 => true,
        else => code >= 3000 and code <= 4999,
    };
}

fn handleWsFrame(loop: *eventloop.Loop, conn: *Connection, hdr: ws.Header, payload: []u8) void {
    switch (hdr.opcode) {
        .text => wsDeliverToApp(loop, conn, 0x1, payload, hdr.rsv1),
        .binary => wsDeliverToApp(loop, conn, 0x2, payload, hdr.rsv1),
        .close => {
            // RFC 6455 §5.5.1: echo the peer's close code back. A 1-byte
            // payload is malformed and a bad/reserved code is a protocol
            // error → reply 1002; an empty close → reply 1000.
            var echo_code: u16 = 1000;
            if (payload.len == 1) {
                echo_code = 1002;
            } else if (payload.len >= 2) {
                const code = (@as(u16, payload[0]) << 8) | @as(u16, payload[1]);
                echo_code = if (validCloseCode(code)) code else 1002;
            }
            sendCloseFrame(conn, echo_code) catch {};
            conn.keep_alive = false;
            flushOutbound(loop, conn);
        },
        .ping => {
            // Auto-pong with the same payload (v0.10 doesn't surface pings
            // to the application).
            sendControlFrame(conn, .pong, payload) catch {};
            flushOutbound(loop, conn);
        },
        .pong => {}, // Unsolicited pongs are ignored.
        else => wsTeardown(loop, conn),
    }
}

/// v1.7.1 — walk the live-WS list and flush any bytes the consumer
/// produced via `channel_layer.group_send` / direct `self.send(...)`
/// since the last tick. The pump above (`httpGlobalPump`) advanced
/// the asyncio loop; this step turns the resulting Python-side
/// outgoing buffers into wire bytes. Without this, group_send
/// messages sat in `_WsState.outgoing` forever (the existing
/// drain path only fired on inbound traffic).
///
/// Single batched Python call (`bridge.wsDrainAll`) returns the
/// entries we need so we don't acquire the GIL once per live WS
/// conn each tick — critical for high-fanout deployments where
/// 200 conns × 20 Hz pump would otherwise be 4 000 GIL hops/s.
fn drainH2WsOutbound(loop: *eventloop.Loop) void {
    const rt = loopRuntime(loop);
    var node = rt.h2_ws_head;
    while (node) |conn| {
        const next = conn.h2_ws_next;
        if (conn.state == .http2 and h2AnyWs(conn)) {
            _ = h2DrainWs(conn);
            if (conn.write_pos < conn.write_buf.len) {
                loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                    loop.remove(conn.fd);
                    conn.destroy();
                    node = next;
                    continue;
                };
                doWrite(loop, conn);
            }
        }
        node = next;
    }
}

fn drainWsOutbound(loop: *eventloop.Loop) void {
    const rt = loopRuntime(loop);
    if (rt.ws_head == null) return;
    const allocator = std.heap.c_allocator;
    const entries = bridge.wsDrainAll(allocator) orelse return;
    if (entries.len == 0) return;
    defer allocator.free(entries);
    // Look up each entry's conn by walking the WS list once and
    // building a small handle→conn vector — O(N+M) on the active-
    // WS set + the dirty subset; both stay small in practice.
    for (entries) |entry| {
        var node = rt.ws_head;
        var target: ?*Connection = null;
        while (node) |conn| {
            if (conn.data.websocket.handle == entry.handle) {
                target = conn;
                break;
            }
            node = conn.data.websocket.list_next;
        }
        if (target) |conn| {
            if (entry.frames.len > 0) {
                queueFrames(conn, entry.frames);
                flushOutbound(loop, conn);
            } else if (entry.done) {
                conn.keep_alive = false;
                if (entry.frames.len > 0) allocator.free(entry.frames);
            }
        } else {
            // Stale entry (the conn died between drain + walk).
            // Don't leak the buffer.
            if (entry.frames.len > 0) allocator.free(entry.frames);
        }
    }
}

fn wsDeliverToApp(loop: *eventloop.Loop, conn: *Connection, opcode: u8, payload: []const u8, rsv1: bool) void {
    const tick = bridge.wsEvent(conn.data.websocket.handle, opcode, payload, rsv1, conn.allocator) orelse {
        wsTeardown(loop, conn);
        return;
    };

    queueFrames(conn, tick.frames);
    if (tick.done) conn.keep_alive = false;

    flushOutbound(loop, conn);
}

/// Append `frames` (transferred ownership) onto the connection's write
/// buffer. If write_buf is currently being drained, we concatenate; if not,
/// we replace.
fn queueFrames(conn: *Connection, frames: []u8) void {
    // Convention: empty slice means "no allocation made" (see copyBytes).
    if (frames.len == 0) return;
    if (conn.write_buf.len == conn.write_pos) {
        if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
        conn.write_buf = frames;
        conn.write_pos = 0;
        return;
    }

    const remaining_old = conn.write_buf[conn.write_pos..];
    const combined = conn.allocator.alloc(u8, remaining_old.len + frames.len) catch {
        conn.allocator.free(frames);
        return;
    };
    @memcpy(combined[0..remaining_old.len], remaining_old);
    @memcpy(combined[remaining_old.len..], frames);
    conn.allocator.free(conn.write_buf);
    conn.allocator.free(frames);
    conn.write_buf = combined;
    conn.write_pos = 0;
}

fn flushOutbound(loop: *eventloop.Loop, conn: *Connection) void {
    if (conn.write_buf.len > conn.write_pos) {
        if (conn.state != .writing) {
            conn.state = .writing;
            loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
                wsTeardown(loop, conn);
                return;
            };
        }
        doWrite(loop, conn);
        return;
    }

    if (!conn.keep_alive) {
        wsTeardown(loop, conn);
    }
}

fn sendCloseFrame(conn: *Connection, code: u16) !void {
    // Recorded before the write so destroy() can pass the reason on to
    // the app even if the socket dies before the frame drains.
    conn.data.websocket.close_sent = code;
    const payload = [_]u8{ @intCast((code >> 8) & 0xFF), @intCast(code & 0xFF) };
    const frame_size = ws.frameSize(payload.len);
    const buf = try conn.allocator.alloc(u8, frame_size);
    _ = try ws.writeFrame(buf, .close, &payload);
    queueFrames(conn, buf);
}

fn sendControlFrame(conn: *Connection, opcode: ws.Opcode, payload: []const u8) !void {
    const frame_size = ws.frameSize(payload.len);
    const buf = try conn.allocator.alloc(u8, frame_size);
    _ = try ws.writeFrame(buf, opcode, payload);
    queueFrames(conn, buf);
}

fn wsAfterWrite(loop: *eventloop.Loop, conn: *Connection) void {
    if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
    conn.write_buf = &.{};
    conn.write_pos = 0;

    // First call after the handshake we still hold the parsed HTTP request
    // (so startWebSocket could read its headers). Compact past the upgrade
    // head and reset the HTTP request slots. Subsequent calls happen from
    // inside doReadWs's loop — that loop will compact the consumed frame
    // itself and keep going, so we MUST NOT recurse into doReadWs from
    // here on the non-first path or we'll re-process the same frame.
    const first_call = conn.parsed != null;
    if (first_call) {
        const data = conn.read_buf.?.data;
        const consumed_end = conn.body_offset + conn.body_len;
        const leftover = conn.read_total - consumed_end;
        if (leftover > 0) {
            var i: usize = 0;
            while (i < leftover) : (i += 1) {
                data[i] = data[consumed_end + i];
            }
        }
        conn.read_total = leftover;
        conn.parsed = null;
        conn.body_offset = 0;
        conn.body_len = 0;
    }

    if (!conn.keep_alive) {
        wsTeardown(loop, conn);
        return;
    }

    conn.state = .reading;
    loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
        wsTeardown(loop, conn);
        return;
    };

    // Only on the first call may we have bytes the outer code hasn't seen
    // (frames piggybacked on the upgrade request). On later calls the
    // outer doReadWs loop is already in charge of draining the buffer.
    if (first_call and conn.read_total > 0) {
        doReadWs(loop, conn);
        return;
    }

    // For TLS: OpenSSL may have already decrypted the next frame; only
    // surface this on the first call for the same reason.
    if (first_call) {
        if (conn.ssl) |s| {
            if (tls.pending(s) > 0) doReadWs(loop, conn);
        }
    }
}

fn wsTeardown(loop: *eventloop.Loop, conn: *Connection) void {
    // v1.7.1: WS-CLOSE log + bridge.wsDisconnect now happen inside
    // `Connection.destroy()` so every teardown path emits them
    // (including `doWrite` .closed/.fatal which used to skip).
    // This wrapper just remains as the canonical "epoll-unregister +
    // free" entry point for the WS-specific call sites.
    loop.remove(conn.fd);
    conn.destroy();
}

/// Reset connection state for the next keep-alive request. If pipelined
/// bytes are sitting in the buffer past the consumed body, keep the buffer
/// and compact them to the front. Otherwise release the buffer to the pool
/// — the connection is truly idle and shouldn't tie up 16 KiB until the
/// peer sends more bytes.
fn keepAliveReset(loop: *eventloop.Loop, conn: *Connection) void {
    // For chunked requests we consumed up to `chunk_consumed` raw bytes of
    // chunked encoding (not `body_len`, which is the *decoded* length and
    // is always shorter).
    const consumed_end = if (conn.parsed != null and conn.parsed.?.is_chunked)
        conn.body_offset + conn.chunk_consumed
    else
        conn.body_offset + conn.body_len;
    const leftover = conn.read_total - consumed_end;

    // Clear the parsed-request slots BEFORE potentially releasing the read
    // buffer (which since v0.12.1 also owns the headers slice the parsed
    // request points into). After this point conn.parsed.headers must not
    // be accessed.
    conn.parsed = null;
    conn.body_offset = 0;
    conn.body_len = 0;
    conn.chunk_state = http.ChunkState.init();
    conn.chunk_consumed = 0;
    conn.chunk_decoded = 0;

    if (leftover > 0) {
        const data = conn.read_buf.?.data;
        // Forward in-place copy: dest_start (0) < src_start (consumed_end),
        // so a left-to-right loop handles overlap correctly.
        var i: usize = 0;
        while (i < leftover) : (i += 1) {
            data[i] = data[consumed_end + i];
        }
        conn.read_total = leftover;
    } else {
        // Idle: hand the buffer back so RSS isn't held hostage by an idle
        // keep-alive connection. This also frees the headers array bundled
        // into the same Buffer (v0.12.1).
        conn.releaseBuffer();
        conn.read_total = 0;
    }

    if (conn.write_buf.len > 0) {
        conn.allocator.free(conn.write_buf);
        conn.write_buf = &.{};
    }
    conn.write_pos = 0;
    conn.state = .reading;
    conn.keep_alive = false;
    // Streaming dispatch is finished by the time we reach keepAliveReset
    // (doWrite only falls through here once tick.done is true). Python has
    // already popped the per-request state; clear our handle.
    conn.dispatch_handle = 0;
    conn.dispatch_active = false;
    // One more request fully served on this connection. The cap is checked
    // in dispatch() on the *next* request via `keepalive_request_count + 1
    // >= max_keepalive_requests`, so we never reach this point past the cap.
    conn.keepalive_request_count += 1;
    // Idle keep-alive deadline. If pipelined bytes are present we'll re-arm
    // to header_timeout / body_timeout below as soon as they're observed.
    conn.armTimer(g_timeouts.keep_alive_secs);

    loop.modify(conn.fd, @ptrCast(conn), true, false) catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };

    if (leftover > 0) {
        // We already have data for the next request — restart the
        // header-phase clock instead of leaving the keep-alive deadline
        // running, which would unfairly count this request's parsing
        // window against the previous one's idle window.
        conn.armTimer(g_timeouts.header_secs);
        tryParsePipelined(loop, conn);
        return;
    }

    // For TLS: even with no plaintext leftover, OpenSSL may have already
    // received and decrypted the next request into its own buffer. epoll
    // won't tell us about that — drain explicitly.
    if (conn.ssl) |ssl| {
        if (tls.pending(ssl) > 0) {
            doRead(loop, conn);
        }
    }
}

fn tryParsePipelined(loop: *eventloop.Loop, conn: *Connection) void {
    const data = conn.read_buf.?.data;
    if (http.parse(data[0..conn.read_total], &conn.read_buf.?.headers)) |req| {
        if (g_limits.max_request_uri > 0 and req.target().len > g_limits.max_request_uri) {
            sendStatus(loop, conn, 414, "URI Too Long");
            return;
        }
        conn.parsed = req;
        conn.body_offset = req.body_offset;
        // Pipelined parse succeeded — same transition as in doReadHttp.
        conn.armTimer(g_timeouts.body_secs);
        if (req.is_chunked) {
            conn.chunk_state = http.ChunkState.init();
            conn.chunk_consumed = 0;
            conn.chunk_decoded = 0;
            // Try to decode whatever bytes we already have past the head.
            const body_buf = data[conn.body_offset..];
            const body_buf_len = conn.read_total - conn.body_offset;
            switch (http.decodeChunkedInPlace(
                body_buf,
                body_buf_len,
                &conn.chunk_state,
                &conn.chunk_consumed,
                &conn.chunk_decoded,
            )) {
                .needs_more => {
                    if (g_limits.max_request_body > 0 and conn.chunk_decoded > g_limits.max_request_body) {
                        sendStatus(loop, conn, 413, "Content Too Large");
                        return;
                    }
                },
                .done => {
                    conn.body_len = conn.chunk_decoded;
                    if (g_limits.max_request_body > 0 and conn.body_len > g_limits.max_request_body) {
                        sendStatus(loop, conn, 413, "Content Too Large");
                        return;
                    }
                    dispatch(loop, conn);
                },
                .invalid => sendStatus(loop, conn, 400, "Bad Request"),
            }
        } else {
            conn.body_len = req.content_length orelse 0;
            if (g_limits.max_request_body > 0 and conn.body_len > g_limits.max_request_body) {
                sendStatus(loop, conn, 413, "Content Too Large");
                return;
            }
            if (conn.body_offset + conn.body_len > data.len) {
                if (data.len < pool_mod.LARGE_DATA_SIZE and
                    conn.body_offset + conn.body_len <= pool_mod.LARGE_DATA_SIZE)
                {
                    // Same upgrade dance as in doReadHttp.
                    conn.parsed = null;
                    conn.upgradeBuffer() catch {
                        sendStatus(loop, conn, 503, "Service Unavailable");
                        return;
                    };
                    const big = conn.read_buf.?.data;
                    const reparsed = http.parse(big[0..conn.read_total], &conn.read_buf.?.headers) catch {
                        sendStatus(loop, conn, 400, "Bad Request");
                        return;
                    };
                    conn.parsed = reparsed;
                    conn.body_offset = reparsed.body_offset;
                    conn.body_len = reparsed.content_length orelse 0;
                } else {
                    // v1.14: the body exceeds every buffer tier, so stream
                    // it instead of rejecting it. This is the pipelined
                    // counterpart of the same branch in doReadHttp.
                    if (wantsExpectContinue(conn.parsed.?)) {
                        if (!sendContinue(conn)) {
                            loop.remove(conn.fd);
                            conn.destroy();
                            return;
                        }
                    }
                    dispatchStreaming(loop, conn);
                    return;
                }
            }
            if (wantsExpectContinue(conn.parsed.?)) {
                if (!sendContinue(conn)) {
                    loop.remove(conn.fd);
                    conn.destroy();
                    return;
                }
            }
            if (conn.read_total >= conn.body_offset + conn.body_len) {
                dispatch(loop, conn);
            }
            // else: need more body bytes; wait for next read event.
        }
    } else |err| switch (err) {
        error.Incomplete => {}, // wait for more
        else => {
            std.log.warn("pipelined parse failed: {s}", .{@errorName(err)});
            sendStatus(loop, conn, 400, "Bad Request");
        },
    }
}

fn sendStatus(loop: *eventloop.Loop, conn: *Connection, code: u16, reason: []const u8) void {
    var stack_buf: [512]u8 = undefined;
    const formatted = std.fmt.bufPrint(
        &stack_buf,
        "HTTP/1.1 {d} {s}\r\n" ++
            "{s}" ++
            "Content-Length: 0\r\n" ++
            "Connection: close\r\n" ++
            "\r\n",
        .{ code, reason, g_server_line },
    ) catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };

    const heap = conn.allocator.alloc(u8, formatted.len) catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    @memcpy(heap, formatted);

    if (conn.write_buf.len > 0) conn.allocator.free(conn.write_buf);
    conn.write_buf = heap;
    conn.write_pos = 0;
    conn.state = .writing;
    // Errors always close — parser/state may be stale, can't safely keep-alive.
    conn.keep_alive = false;
    // Make the access log + status counters see this code, even on early-
    // error paths that never reach the streaming dispatch tick.
    conn.response_status = code;
    conn.armTimer(g_timeouts.write_secs);

    loop.modify(conn.fd, @ptrCast(conn), false, true) catch {
        loop.remove(conn.fd);
        conn.destroy();
        return;
    };
    doWrite(loop, conn);
}
