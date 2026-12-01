// Thin wrapper over OpenSSL for the v0.9 TLS termination path.
//
// Single-cert / single-key per server. Server-only (no mTLS). No SNI,
// no ALPN, no client cert verification. The OpenSSL state machine handles
// renegotiation and protocol details; we just plumb its WANT_READ /
// WANT_WRITE signals into our epoll interest model.
//
// v1.3 change: OpenSSL is no longer linked at build time. The first
// `newContext()` call `dlopen`s libssl and resolves all symbols via
// `dlsym`. Plain-HTTP deployments therefore don't pay any OpenSSL cost —
// the lib is never mapped into the process. The wheel itself is also
// smaller because auditwheel has no DT_NEEDED entry to vendor.

const std = @import("std");
const builtin = @import("builtin");

const dl = @import("dlfcn");

// Opaque types — we never look inside an SSL or SSL_CTX struct, so we
// don't need OpenSSL's headers to typecheck pointer arguments.
pub const Ssl = opaque {};
pub const Ctx = opaque {};
const Method = opaque {};

// Constants we'd previously pulled from `<openssl/ssl.h>`. These are part
// of the OpenSSL ABI and have been stable across 1.0.2 / 1.1 / 3.x.
const SSL_FILETYPE_PEM: c_int = 1;
const TLS1_2_VERSION: c_int = 0x0303;
const SSL_CTRL_SET_MIN_PROTO_VERSION: c_int = 123;
const SSL_CTRL_SET_SESS_CACHE_MODE: c_int = 44;
const SSL_CTRL_SET_SESS_CACHE_SIZE: c_int = 42;
const SSL_SESS_CACHE_SERVER: c_long = 0x0002;
const SSL_ERROR_WANT_READ: c_int = 2;
const SSL_ERROR_WANT_WRITE: c_int = 3;
const SSL_ERROR_SYSCALL: c_int = 5;
const SSL_ERROR_ZERO_RETURN: c_int = 6;

// Function-pointer table. All start as null; `loadFuncs()` populates them
// on first use via dlopen + dlsym. We resolve every function up-front
// once libssl is loaded so subsequent TLS calls are just an indirect call
// (one extra cache miss vs the linked path; negligible).
const Funcs = struct {
    TLS_server_method: *const fn () callconv(.c) ?*Method,
    SSL_CTX_new: *const fn (?*Method) callconv(.c) ?*Ctx,
    SSL_CTX_free: *const fn (*Ctx) callconv(.c) void,
    SSL_CTX_ctrl: *const fn (*Ctx, c_int, c_long, ?*anyopaque) callconv(.c) c_long,
    SSL_CTX_use_certificate_chain_file: *const fn (*Ctx, [*c]const u8) callconv(.c) c_int,
    SSL_CTX_use_PrivateKey_file: *const fn (*Ctx, [*c]const u8, c_int) callconv(.c) c_int,
    SSL_CTX_check_private_key: *const fn (*Ctx) callconv(.c) c_int,
    SSL_CTX_load_verify_locations: *const fn (*Ctx, [*c]const u8, [*c]const u8) callconv(.c) c_int,
    SSL_CTX_set_verify: *const fn (*Ctx, c_int, ?*anyopaque) callconv(.c) void,
    SSL_CTX_set_cipher_list: *const fn (*Ctx, [*c]const u8) callconv(.c) c_int,
    SSL_CTX_set_default_passwd_cb: *const fn (*Ctx, PasswdCb) callconv(.c) void,
    SSL_CTX_set_default_passwd_cb_userdata: *const fn (*Ctx, ?*anyopaque) callconv(.c) void,
    SSL_CTX_set_alpn_protos: *const fn (*Ctx, [*c]const u8, c_uint) callconv(.c) c_int,
    // Server-side ALPN selection. Unlike SSL_CTX_set_alpn_protos (which is the
    // *client* offer list), a server picks the protocol from the client's
    // offer via this callback. Setting only the protos list on a server has no
    // effect — which is why h2 never negotiated before v1.11.
    SSL_CTX_set_alpn_select_cb: *const fn (*Ctx, AlpnSelectCb, ?*anyopaque) callconv(.c) void,
    // v1.15 SNI (multi-certificate). `SSL_CTX_callback_ctrl` installs the
    // servername callback (cmd 53); `SSL_CTX_ctrl` with cmd 54 attaches the
    // arg. `SSL_set_SSL_CTX` swaps the connection onto the matched context.
    SSL_CTX_callback_ctrl: *const fn (*Ctx, c_int, ?*const anyopaque) callconv(.c) c_long,
    SSL_set_SSL_CTX: *const fn (*Ssl, *Ctx) callconv(.c) ?*Ctx,
    SSL_get_servername: *const fn (*Ssl, c_int) callconv(.c) [*c]const u8,
    SSL_new: *const fn (*Ctx) callconv(.c) ?*Ssl,
    SSL_free: *const fn (*Ssl) callconv(.c) void,
    SSL_set_fd: *const fn (*Ssl, c_int) callconv(.c) c_int,
    SSL_shutdown: *const fn (*Ssl) callconv(.c) c_int,
    SSL_accept: *const fn (*Ssl) callconv(.c) c_int,
    SSL_read: *const fn (*Ssl, [*]u8, c_int) callconv(.c) c_int,
    SSL_write: *const fn (*Ssl, [*]const u8, c_int) callconv(.c) c_int,
    SSL_pending: *const fn (*Ssl) callconv(.c) c_int,
    SSL_get_error: *const fn (*Ssl, c_int) callconv(.c) c_int,
    SSL_session_reused: *const fn (*Ssl) callconv(.c) c_int,
    SSL_get0_alpn_selected: *const fn (*Ssl, [*c][*c]const u8, [*c]c_uint) callconv(.c) void,
    // Identity query: LibreSSL exports every symbol above under the same
    // names, but its structs are ABI-incompatible with OpenSSL 3 — running
    // our calls against it corrupts the heap (SIGABRT on first handshake).
    OpenSSL_version: *const fn (c_int) callconv(.c) [*:0]const u8,
};

// Server ALPN selection callback type (OpenSSL `SSL_CTX_alpn_select_cb_func`).
pub const AlpnSelectCb = *const fn (
    *Ssl,
    [*c][*c]const u8, // out: selected protocol
    [*c]u8, // outlen
    [*c]const u8, // in: client's offered list (length-prefixed)
    c_uint, // inlen
    ?*anyopaque, // arg
) callconv(.c) c_int;

const SSL_TLSEXT_ERR_OK: c_int = 0;
const SSL_TLSEXT_ERR_NOACK: c_int = 3;
const SSL_CTRL_SET_TLSEXT_SERVERNAME_CB: c_int = 53;
const SSL_CTRL_SET_TLSEXT_SERVERNAME_ARG: c_int = 54;
const TLSEXT_NAMETYPE_host_name: c_int = 0;

const SniEntry = struct { host: []const u8, ctx: *Ctx };
const SniConfig = struct { entries: []SniEntry };

/// SNI callback: pick the per-host context for the handshake. Unknown names
/// keep the default certificate (NOACK), which is what browsers expect.
fn sniSelect(
    ssl: *Ssl,
    ad: [*c]c_int,
    arg: ?*anyopaque,
) callconv(.c) c_int {
    _ = ad;
    const cfg: *SniConfig = @ptrCast(@alignCast(arg orelse return SSL_TLSEXT_ERR_NOACK));
    const f = funcs orelse return SSL_TLSEXT_ERR_NOACK;
    const name_ptr = f.SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
    if (name_ptr == null) return SSL_TLSEXT_ERR_NOACK;
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));
    for (cfg.entries) |e| {
        if (std.ascii.eqlIgnoreCase(name, e.host)) {
            _ = f.SSL_set_SSL_CTX(ssl, e.ctx);
            return SSL_TLSEXT_ERR_OK;
        }
    }
    return SSL_TLSEXT_ERR_NOACK;
}

// Pick "h2" from the client's ALPN offer if present; otherwise decline (the
// handshake then proceeds with no ALPN and saltare serves HTTP/1.1). Only
// registered when the operator enabled HTTP/2, so an h2-capable client talking
// to an http2=false server cleanly falls back to 1.1.
fn alpnSelectH2(
    ssl: *Ssl,
    out: [*c][*c]const u8,
    outlen: [*c]u8,
    input: [*c]const u8,
    inlen: c_uint,
    arg: ?*anyopaque,
) callconv(.c) c_int {
    _ = ssl;
    _ = arg;
    var i: c_uint = 0;
    while (i < inlen) {
        const plen: u8 = input[i];
        const start = i + 1;
        if (start + plen > inlen) break;
        if (plen == 2 and input[start] == 'h' and input[start + 1] == '2') {
            out.* = input + start;
            outlen.* = plen;
            return SSL_TLSEXT_ERR_OK;
        }
        i = start + plen;
    }
    return SSL_TLSEXT_ERR_NOACK;
}

const SSL_VERIFY_NONE: c_int = 0x00;
const SSL_VERIFY_PEER: c_int = 0x01;
const SSL_VERIFY_FAIL_IF_NO_PEER_CERT: c_int = 0x02;

const PasswdCb = *const fn ([*c]u8, c_int, c_int, ?*anyopaque) callconv(.c) c_int;

/// v1.14: password for an encrypted private key. Set once before the
/// context is built; the callback below is invoked synchronously inside
/// `SSL_CTX_use_PrivateKey_file`.
var g_key_password: ?[*:0]const u8 = null;

fn passwordCb(buf: [*c]u8, size: c_int, rwflag: c_int, userdata: ?*anyopaque) callconv(.c) c_int {
    _ = rwflag;
    _ = userdata;
    const pw = g_key_password orelse return 0;
    const pw_slice = std.mem.span(pw);
    if (size <= 0) return 0;
    const n = @min(pw_slice.len, @as(usize, @intCast(size - 1)));
    @memcpy(buf[0..n], pw_slice[0..n]);
    buf[n] = 0;
    return @intCast(n);
}

var funcs: ?Funcs = null;
var libssl_handle: ?*anyopaque = null;

/// SONAME variants we try in order. Modern systems (Debian/Ubuntu 22+,
/// RHEL 9+, manylinux_2_28) ship libssl.so.3; older long-tail keeps
/// .so.1.1 around. Stop at the first one that loads *and* identifies as
/// OpenSSL (see loadFuncs).
///
/// v1.12 (macOS): two hazards here. (1) Bare `libssl.3.dylib` resolves via
/// dyld's default search path, which does not include keg-only Homebrew
/// dirs — so the absolute Homebrew paths come first and skip the search
/// entirely. (2) The system `libssl.dylib` is LibreSSL, which exports
/// every symbol we need under identical names but with incompatible
/// structs; loading it aborts the process on the first handshake.
/// loadFuncs therefore rejects anything whose version string is not
/// "OpenSSL ..." and keeps trying later candidates.
const SONAMES = [_][:0]const u8{
    "libssl.so.3",
    "libssl.so.1.1",
    "libssl.so", // some distros ship the unversioned dev symlink
    "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib", // macOS arm64 Homebrew
    "/usr/local/opt/openssl@3/lib/libssl.3.dylib", // macOS Intel Homebrew
    "libssl.3.dylib", // macOS + Homebrew openssl@3 on the search path
    // NOTE: no bare `libssl.dylib` on macOS. The system one is LibreSSL
    // (same symbols, incompatible structs → SIGABRT), and macOS has not
    // shipped real OpenSSL since 10.6, so the bare name can never resolve
    // to anything usable. Worse, dlopen'ing it in a process that has not
    // already loaded it aborts outright.
    "libssl.1.1.dylib",
};

const OPENSSL_VERSION_QUERY: c_int = 0;

fn loadFuncs() bool {
    if (funcs != null) return true;

    for (SONAMES) |name| {
        const h = dl.dlopen(name.ptr, dl.RTLD_NOW | dl.RTLD_GLOBAL);
        if (h == null) continue;
        // Resolve every symbol up front. If any one is missing we treat
        // this candidate as a failure — partial resolution would leak
        // null function pointers into the hot path.
        var f: Funcs = undefined;
        var resolved = true;
        inline for (@typeInfo(Funcs).@"struct".field_names) |field_name| {
            const sym = dl.dlsym(h, field_name.ptr);
            if (sym == null) {
                resolved = false;
                break;
            }
            @field(f, field_name) = @ptrCast(@alignCast(sym));
        }
        if (!resolved) {
            _ = dl.dlclose(h);
            continue;
        }
        // Reject LibreSSL (and anything else impersonating the ABI):
        // same symbols, different structs, heap corruption at runtime.
        const ver = std.mem.span(f.OpenSSL_version(OPENSSL_VERSION_QUERY));
        if (!std.mem.startsWith(u8, ver, "OpenSSL ")) {
            _ = dl.dlclose(h);
            continue;
        }
        libssl_handle = h;
        funcs = f;
        return true;
    }
    return false;
}

pub const InitError = error{
    LibSslNotFound,
    SslCtxNew,
    LoadCert,
    LoadKey,
    PrivateKeyMismatch,
};

/// Build an `SSL_CTX` configured for serving TLS 1.2+ with the given
/// certificate chain and private key (both PEM-encoded). Caller owns the
/// returned pointer and must free it with `freeContext`.
///
/// Returns `LibSslNotFound` if libssl can't be `dlopen`'d. Plain-HTTP
/// deployments never call this, so the lib is never loaded.
///
/// `session_cache_size` configures OpenSSL's server-side session cache.
/// Zero disables caching (every connection negotiates from scratch).
/// Non-zero enables it; ~20 KiB resident per cached session at peak.
// v1.5: kTLS — kernel TLS offload. With OpenSSL ≥ 3.0, setting
// `SSL_OP_ENABLE_KTLS` on the context tells OpenSSL to push cipher
// state into the kernel after handshake, so subsequent writes go
// straight from kernel buffers to the wire (and `sendfile(2)`
// works on TLS sockets — exactly the gap saltare's v1.4 sendfile
// path had). Plus `SSL_OP_ENABLE_KTLS_TX_ZEROCOPY_SENDFILE` (≥ 3.2)
// avoids a TX copy. Constants are public ABI; safe to hard-code.
const SSL_OP_ENABLE_KTLS: c_long = 0x00000008;
const SSL_OP_ENABLE_KTLS_TX_ZEROCOPY_SENDFILE: c_long = 0x00000010;
const SSL_CTRL_OPTIONS: c_int = 32;

fn buildContext(
    cert_file: [*c]const u8,
    key_file: [*c]const u8,
    session_cache_size: u32,
    ca_file: [*c]const u8,
    verify_client: bool,
    enable_ktls: bool,
    enable_http2: bool,
    ciphers: [*c]const u8,
    min_version: [*c]const u8,
    cert_reqs: c_int,
    key_password: [*c]const u8,
) InitError!*Ctx {
    if (!loadFuncs()) return InitError.LibSslNotFound;
    const f = funcs.?;

    const method = f.TLS_server_method();
    const ctx = f.SSL_CTX_new(method) orelse return InitError.SslCtxNew;
    errdefer f.SSL_CTX_free(ctx);

    // Refuse anything older than TLS 1.2 — TLS 1.0/1.1 are obsolete.
    // SSL_CTX_set_min_proto_version is a macro in the headers; the actual
    // ABI call is SSL_CTX_ctrl with cmd=SET_MIN_PROTO_VERSION.
    var min_ver: c_long = TLS1_2_VERSION;
    if (min_version != null) {
        const mv = std.mem.span(min_version);
        if (std.mem.eql(u8, mv, "tls1.3")) min_ver = 0x0304;
    }
    _ = f.SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, min_ver, null);

    if (ciphers != null) {
        if (f.SSL_CTX_set_cipher_list(ctx, ciphers) != 1) {
            return InitError.LoadCert;
        }
    }

    if (session_cache_size > 0) {
        _ = f.SSL_CTX_ctrl(ctx, SSL_CTRL_SET_SESS_CACHE_MODE, SSL_SESS_CACHE_SERVER, null);
        _ = f.SSL_CTX_ctrl(ctx, SSL_CTRL_SET_SESS_CACHE_SIZE, @intCast(session_cache_size), null);
    }

    if (key_password != null) {
        g_key_password = key_password;
        f.SSL_CTX_set_default_passwd_cb(ctx, &passwordCb);
        f.SSL_CTX_set_default_passwd_cb_userdata(ctx, null);
    }
    defer g_key_password = null;

    if (f.SSL_CTX_use_certificate_chain_file(ctx, cert_file) != 1) {
        return InitError.LoadCert;
    }
    if (f.SSL_CTX_use_PrivateKey_file(ctx, key_file, SSL_FILETYPE_PEM) != 1) {
        return InitError.LoadKey;
    }
    if (f.SSL_CTX_check_private_key(ctx) != 1) {
        return InitError.PrivateKeyMismatch;
    }

    // mTLS: load the CA bundle the operator wants to verify clients
    // against. With `verify_client=true` we set
    // `SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT` so any
    // connection without a valid client cert is rejected at handshake.
    if (ca_file != null) {
        if (f.SSL_CTX_load_verify_locations(ctx, ca_file, null) != 1) {
            return InitError.LoadCert;
        }
    }
    if (verify_client or cert_reqs > 0) {
        const reqs: c_int = switch (cert_reqs) {
            2 => SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT,
            1 => SSL_VERIFY_PEER,
            else => SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT,
        };
        f.SSL_CTX_set_verify(ctx, reqs, null);
    }

    // v1.12 (macOS): kernel TLS is Linux-only — don't ask OpenSSL for
    // it on Darwin. server.zig already forces g_ktls_enabled off there;
    // this keeps the SSL_CTX option mask clean too.
    if (enable_ktls and comptime builtin.os.tag == .linux) {
        // SSL_CTX_set_options is a macro over SSL_CTX_ctrl with
        // cmd=SSL_CTRL_OPTIONS. Returns the new option mask. We don't
        // care about the return — failure to set on OpenSSL < 3.0
        // (where the bit is 0) is harmless: the option is ignored,
        // OpenSSL falls back to userspace TLS, sendfile-over-TLS keeps
        // returning 500. Zero RAM cost when off.
        const ktls_bits = SSL_OP_ENABLE_KTLS | SSL_OP_ENABLE_KTLS_TX_ZEROCOPY_SENDFILE;
        _ = f.SSL_CTX_ctrl(ctx, SSL_CTRL_OPTIONS, ktls_bits, null);
    }

    // v1.9/v1.11: HTTP/2 ALPN. A *server* selects the protocol from the
    // client's offer via SSL_CTX_set_alpn_select_cb (RFC 7540 §3.3). v1.9 set
    // SSL_CTX_set_alpn_protos instead — that is the client-offer API and is a
    // no-op on a server, so h2 never actually negotiated. Only register the
    // callback when HTTP/2 is enabled; otherwise the handshake omits ALPN and
    // the connection serves HTTP/1.1.
    if (enable_http2) {
        f.SSL_CTX_set_alpn_select_cb(ctx, &alpnSelectH2, null);
    }

    return ctx;
}

pub fn newContext(
    cert_file: [*c]const u8,
    key_file: [*c]const u8,
    session_cache_size: u32,
    ca_file: [*c]const u8,
    verify_client: bool,
    enable_ktls: bool,
    enable_http2: bool,
    ciphers: [*c]const u8,
    min_version: [*c]const u8,
    cert_reqs: c_int,
    key_password: [*c]const u8,
) InitError!*Ctx {
    return buildContext(
        cert_file,
        key_file,
        session_cache_size,
        ca_file,
        verify_client,
        enable_ktls,
        enable_http2,
        ciphers,
        min_version,
        cert_reqs,
        key_password,
    );
}

fn dupeZ(alloc: std.mem.Allocator, bytes: []const u8) ![:0]u8 {
    const buf = try alloc.allocSentinel(u8, bytes.len, 0);
    @memcpy(buf[0..bytes.len], bytes);
    return buf;
}

/// v1.15: default certificate plus per-host SNI certificates.
/// `sni_csv` is `host|cert|key;host|cert|key` (paths must not contain `|`
/// or `;`). The default context and every SNI context share ciphers,
/// protocol version, mTLS and ALPN policy. The SNI config is intentionally
/// process-lifetime: contexts live until the server exits.
pub fn newContextSni(
    cert_file: [*c]const u8,
    key_file: [*c]const u8,
    session_cache_size: u32,
    ca_file: [*c]const u8,
    verify_client: bool,
    enable_ktls: bool,
    enable_http2: bool,
    ciphers: [*c]const u8,
    min_version: [*c]const u8,
    cert_reqs: c_int,
    key_password: [*c]const u8,
    sni_csv: [*c]const u8,
) InitError!*Ctx {
    const default_ctx = try buildContext(
        cert_file,
        key_file,
        session_cache_size,
        ca_file,
        verify_client,
        enable_ktls,
        enable_http2,
        ciphers,
        min_version,
        cert_reqs,
        key_password,
    );
    if (sni_csv == null) return default_ctx;
    const csv = std.mem.span(sni_csv);
    if (csv.len == 0) return default_ctx;
    const f = funcs orelse return default_ctx;

    const alloc = std.heap.c_allocator;
    var entries: std.ArrayList(SniEntry) = .empty;
    var it = std.mem.splitScalar(u8, csv, ';');
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        var parts = std.mem.splitScalar(u8, entry, '|');
        const host = parts.next() orelse continue;
        const cert = parts.next() orelse continue;
        const key = parts.next() orelse continue;
        if (parts.next() != null) continue;
        if (host.len == 0 or cert.len == 0 or key.len == 0) continue;

        const cert_z = dupeZ(alloc, cert) catch continue;
        defer alloc.free(cert_z);
        const key_z = dupeZ(alloc, key) catch continue;
        defer alloc.free(key_z);
        const ctx = buildContext(
            cert_z.ptr,
            key_z.ptr,
            session_cache_size,
            ca_file,
            verify_client,
            enable_ktls,
            enable_http2,
            ciphers,
            min_version,
            cert_reqs,
            key_password,
        ) catch continue;
        entries.append(alloc, .{ .host = host, .ctx = ctx }) catch {
            freeContext(ctx);
            continue;
        };
    }
    if (entries.items.len == 0) {
        entries.deinit(alloc);
        return default_ctx;
    }
    const owned = entries.toOwnedSlice(alloc) catch return default_ctx;
    const cfg = alloc.create(SniConfig) catch return default_ctx;
    cfg.* = .{ .entries = owned };
    _ = f.SSL_CTX_callback_ctrl(
        default_ctx,
        SSL_CTRL_SET_TLSEXT_SERVERNAME_CB,
        @ptrCast(&sniSelect),
    );
    _ = f.SSL_CTX_ctrl(
        default_ctx,
        SSL_CTRL_SET_TLSEXT_SERVERNAME_ARG,
        0,
        @ptrCast(cfg),
    );
    return default_ctx;
}

pub fn freeContext(ctx: *Ctx) void {
    funcs.?.SSL_CTX_free(ctx);
}

/// Wrap an accepted client fd in a fresh SSL session bound to `ctx`.
/// Returns null on allocation/setup failure (caller should close the fd).
pub fn newSsl(ctx: *Ctx, fd: c_int) ?*Ssl {
    const f = funcs.?;
    const ssl = f.SSL_new(ctx) orelse return null;
    if (f.SSL_set_fd(ssl, fd) != 1) {
        f.SSL_free(ssl);
        return null;
    }
    return ssl;
}

pub fn freeSsl(ssl: *Ssl) void {
    const f = funcs.?;
    // Best-effort close_notify. We don't wait for the peer's close_notify;
    // the kernel's TCP FIN is sufficient for HTTP semantics.
    _ = f.SSL_shutdown(ssl);
    f.SSL_free(ssl);
}

pub const IoStatus = enum {
    /// I/O made progress (handshake step done, or n bytes read/written).
    ok,
    /// SSL needs to read more bytes from the socket before it can make
    /// progress — caller should wait for EPOLLIN.
    want_read,
    /// SSL needs to write bytes to the socket — caller should wait for
    /// EPOLLOUT (this happens during renegotiation, not just the handshake).
    want_write,
    /// Peer closed the TLS session cleanly (close_notify or TCP EOF).
    closed,
    /// Hard failure. The connection is unusable.
    fatal,
};

pub fn handshake(ssl: *Ssl) IoStatus {
    const f = funcs.?;
    const r = f.SSL_accept(ssl);
    if (r == 1) return .ok;
    return mapError(ssl, r);
}

pub const ReadResult = struct { status: IoStatus, n: usize };

pub fn read(ssl: *Ssl, buf: []u8) ReadResult {
    const f = funcs.?;
    const r = f.SSL_read(ssl, buf.ptr, @intCast(buf.len));
    if (r > 0) return .{ .status = .ok, .n = @intCast(r) };
    return .{ .status = mapError(ssl, r), .n = 0 };
}

pub const WriteResult = struct { status: IoStatus, n: usize };

pub fn write(ssl: *Ssl, buf: []const u8) WriteResult {
    const f = funcs.?;
    const r = f.SSL_write(ssl, buf.ptr, @intCast(buf.len));
    if (r > 0) return .{ .status = .ok, .n = @intCast(r) };
    return .{ .status = mapError(ssl, r), .n = 0 };
}

/// Bytes already decrypted in SSL's internal buffer that haven't been
/// surfaced by `read` yet. Important between keep-alive requests: the next
/// HTTP request may already be in OpenSSL's buffer with no kernel-level
/// readiness event coming, so the caller must drain it explicitly.
pub fn pending(ssl: *Ssl) usize {
    const f = funcs.?;
    const r = f.SSL_pending(ssl);
    if (r < 0) return 0;
    return @intCast(r);
}

/// True iff this SSL handshake reused a cached server-side session
/// instead of doing a full handshake (RFC 5077 tickets / RFC 8446 PSK).
/// Read once after handshake completes for the
/// `saltare_tls_session_reuse_total` counter — observability into how
/// effective the configured `tls_session_cache_size` is.
pub fn sessionReused(ssl: *Ssl) bool {
    const f = funcs orelse return false;
    return f.SSL_session_reused(ssl) != 0;
}

/// v1.9: Return the negotiated ALPN protocol after a successful TLS
/// handshake, or null if no ALPN was negotiated. Typical values: "h2"
/// (HTTP/2) or "http/1.1" (fallback). The returned slice is valid for
/// the lifetime of the SSL object.
pub fn negotiatedAlpn(ssl: *Ssl) ?[]const u8 {
    const f = funcs orelse return null;
    var proto: [*c]const u8 = undefined;
    var proto_len: c_uint = 0;
    f.SSL_get0_alpn_selected(ssl, &proto, &proto_len);
    if (proto_len == 0) return null;
    return proto[0..proto_len];
}

fn mapError(ssl: *Ssl, ret: c_int) IoStatus {
    const f = funcs.?;
    return switch (f.SSL_get_error(ssl, ret)) {
        SSL_ERROR_WANT_READ => .want_read,
        SSL_ERROR_WANT_WRITE => .want_write,
        // ZERO_RETURN: peer sent close_notify. SYSCALL with ret==0 means TCP
        // EOF before close_notify — treat both as closed for HTTP purposes.
        SSL_ERROR_ZERO_RETURN => .closed,
        SSL_ERROR_SYSCALL => .closed,
        else => .fatal,
    };
}
