const std = @import("std");
const posix = std.posix;
const websocket_zig = @import("websocket_zig");

const WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    const port = 3000;
    const address = try std.net.Address.parseIp("127.0.0.1", port);
    const listener = try posix.socket(address.any.family, posix.SOCK.STREAM, posix.IPPROTO.TCP);
    defer posix.close(listener);

    try posix.setsockopt(listener, posix.SOL.SOCKET, posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
    try posix.bind(listener, &address.any, address.getOsSockLen());
    try posix.listen(listener, 128);

    std.debug.print("Web socket server listening to port {d}...\n", .{port});

    while (true) {
        const socket = posix.accept(listener, null, null, 0) catch |e| {
            std.debug.print("failed to accept connection {any}\n", .{e});
            continue;
        };

        const thread = std.Thread.spawn(.{ .allocator = allocator }, handshake_handler, .{ allocator, socket }) catch |e| {
            std.debug.print("failed to spawn handshake handler thread {any}\n", .{e});
            continue;
        };
        thread.detach();
    }
}

fn handshake_handler(alloc: std.mem.Allocator, socket: posix.socket_t) !void {
    const stream: std.net.Stream = .{ .handle = socket };
    defer posix.close(socket);

    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [4096]u8 = undefined;
    var reader = stream.reader(&read_buffer);
    var writer = stream.writer(&write_buffer);
    const reader_int = &reader.file_reader.interface;

    while (std.mem.indexOf(u8, reader_int.buffer[0..reader_int.end], "\r\n\r\n") == null) {
        try reader_int.fillMore();
    }

    // NOTE: -4 to remove \r\n\r\n
    const packet = reader_int.buffer[0 .. reader_int.end - 4];
    reader_int.tossBuffered();
    var it = std.mem.splitSequence(u8, packet, "\r\n");

    // Start line
    const start_line = it.next() orelse return;
    std.debug.print("{s}\n", .{start_line});
    const http_start_line = parse_start_line(start_line) catch {
        std.debug.print("Error parsing start line\n", .{});
        return;
    };
    std.debug.print("Method: {s}, Target: {s}\n", .{ http_start_line.method, http_start_line.target });

    // Headers
    var headers = std.StringHashMap([]const u8).init(alloc);
    defer {
        var key_it = headers.keyIterator();
        while (key_it.next()) |key| {
            alloc.free(key.*);
        }
        headers.deinit();
    }
    while (it.next()) |line| {
        std.debug.print("{s}\n", .{line});
        const header = parse_header(line) catch {
            std.debug.print("Error parsing headers\n", .{});
            return;
        };

        const header_key = try alloc.dupe(u8, header.key);
        for (0..header_key.len) |i| {
            header_key[i] = std.ascii.toUpper(header_key[i]);
        }
        std.debug.print("Key: {s}, Value: {s}\n", .{ header_key, header.value });
        try headers.put(header_key, header.value);
    }

    if (!std.mem.eql(u8, http_start_line.target, "/ws")) {
        try write_response(&writer.interface, "404", "Not Found");
        return;
    }

    if (!std.mem.eql(u8, http_start_line.method, "GET")) {
        try write_response(&writer.interface, "405", "Method Not Allowed");
        return;
    }

    // Host header check
    _ = headers.get("HOST") orelse {
        try write_response(&writer.interface, "400", "Bad Request");
        return;
    };

    // Upgrade header check
    const upgrade_value = headers.get("UPGRADE") orelse {
        try write_response(&writer.interface, "400", "Bad Request");
        return;
    };
    if (!std.ascii.eqlIgnoreCase(upgrade_value, "websocket")) {
        try write_response(&writer.interface, "400", "Bad Request");
        return;
    }

    // Connection header check
    const conn_value = headers.get("CONNECTION") orelse {
        try write_response(&writer.interface, "400", "Bad Request");
        return;
    };
    if (!std.ascii.eqlIgnoreCase(conn_value, "Upgrade")) {
        try write_response(&writer.interface, "400", "Bad Request");
        return;
    }

    // Sec-WebSocket-Version header check
    const sec_ws_version_value = headers.get("SEC-WEBSOCKET-VERSION") orelse {
        try write_response(&writer.interface, "400", "Bad Request");
        return;
    };
    if (!std.mem.eql(u8, sec_ws_version_value, "13")) {
        try write_response(&writer.interface, "426", "Upgrade Required");
        return;
    }

    // Sec-WebSocket-Key header check
    const sec_ws_key_value = headers.get("SEC-WEBSOCKET-KEY") orelse {
        try write_response(&writer.interface, "400", "Bad Request");
        return;
    };
    const concat_ws_key = try std.fmt.allocPrint(alloc, "{s}{s}", .{ sec_ws_key_value, WS_GUID });
    defer alloc.free(concat_ws_key);
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(concat_ws_key);
    const sha1_ws_key = sha1.finalResult();
    var base64_buf: [128]u8 = undefined;
    const sec_ws_accept = std.base64.standard.Encoder.encode(&base64_buf, &sha1_ws_key);

    try write_ws_accept_response(&writer.interface, sec_ws_accept);

    handle_ws(alloc, reader_int) catch |e| {
        std.debug.print("Error while handling websocket {any}\n", .{e});
    };
    std.debug.print("Closing websocket connection...\n", .{});
}

fn handle_ws(alloc: std.mem.Allocator, reader: *std.io.Reader) !void {
    while (true) {
        std.debug.print("Waiting for WS frame\n", .{});
        const b1 = try reader.takeByte();
        const b2 = try reader.takeByte();
        const frame: WebSocketFrame = .{
            .fin = @intCast((b1 >> 7) & 1),
            .rsv1 = @intCast((b1 >> 6) & 1),
            .rsv2 = @intCast((b1 >> 5) & 1),
            .rsv3 = @intCast((b1 >> 4) & 1),
            .opcode = @intCast((b1 & 0b1111)),
            .mask = @intCast(b2 >> 7),
            .len = @intCast(b2 & 0b1111111)
        };

        std.debug.print("FRAME\n", .{});
        std.debug.print("FIN: {d}, RSV1: {d}, RSV2: {d} RSV3: {d}\n", .{frame.fin, frame.rsv1, frame.rsv2, frame.rsv3});
        std.debug.print("OPCODE: {d}\n", .{frame.opcode});
        std.debug.print("MASK: {d}\n", .{frame.mask});
        std.debug.print("LEN: {d}\n", .{frame.len});

        var payload_len: u64 = frame.len;
        if (payload_len == 126) {
            payload_len = try reader.takeInt(u16, .little);
        } else if (payload_len == 127) {
            payload_len = try reader.takeInt(u64, .little);
        }

        var mask: ?[]u8 = null;
        if (frame.mask == 1) {
            mask = try reader.take(4);
        }

        const payload_orig = try reader.take(payload_len);
        var payload = try alloc.dupe(u8, payload_orig);
        defer alloc.free(payload);
        if (mask) |mask_val| {
            for (0..payload.len) |i| {
                const j = @mod(i, 4);
                payload[i] = payload[i] ^ mask_val[j];
            }
        }

        std.debug.print("PAYLOAD_LEN: {d}\n", .{payload_len});
        std.debug.print("PAYLOAD: {s}\n", .{payload});

        if (frame.fin == 0) {
            // TODO: handle multi fragments
            unreachable;
        }
    }
}

const WebSocketFrame = packed struct {
    fin: u1,
    rsv1: u1,
    rsv2: u1,
    rsv3: u1,
    opcode: u4,
    mask: u1,
    len: u7,
};

const HttpStartLine = struct { method: []const u8, target: []const u8, protocol: HttpProtocols };
const HttpHeader = struct { key: []const u8, value: []const u8 };

const HttpProtocols = enum { HTTP_1_1 };

fn parse_start_line(line: []const u8) !HttpStartLine {
    var it = std.mem.splitScalar(u8, line, ' ');

    const method = it.next() orelse return error.NO_METHOD;
    const target = it.next() orelse return error.NO_TARGET;
    const protocol_buf = it.next() orelse return error.NO_PROTOCOL;

    if (!std.mem.eql(u8, protocol_buf, "HTTP/1.1")) {
        return error.NO_SUPPORTED_PROTOCOL;
    }
    if (it.next() != null) {
        return error.TOO_MANY_ELEMENTS;
    }

    return .{ .method = method, .target = target, .protocol = HttpProtocols.HTTP_1_1 };
}

fn parse_header(line: []const u8) !HttpHeader {
    var it = std.mem.splitSequence(u8, line, ": ");

    const key = it.next() orelse return error.NO_KEY;
    const value = it.next() orelse return error.NO_VALUE;

    if (it.next() != null) {
        return error.TOO_MANY_ELEMENTS;
    }

    return .{ .key = key, .value = value };
}

fn write_response(writer: *std.io.Writer, http_status: []const u8, http_status_desc: []const u8) !void {
    std.debug.print("Sending HTTP response with status {s} {s}\n", .{ http_status, http_status_desc });

    _ = try writer.write("HTTP/1.1 ");
    _ = try writer.write(http_status);
    _ = try writer.write(" ");
    _ = try writer.write(http_status_desc);
    _ = try writer.write("\r\n");

    _ = try writer.write("Content-Length: 0\r\n");
    _ = try writer.write("Server: WS Zig\r\n");
    _ = try writer.write("\r\n");

    try writer.flush();
}

fn write_ws_accept_response(writer: *std.io.Writer, sec_ws_accept: []const u8) !void {
    std.debug.print("Sending HTTP response 101 Switching Protocols with Sec-WebSocket-Accept '{s}'\n", .{sec_ws_accept});

    _ = try writer.write("HTTP/1.1 101 Switching Protocols\r\n");
    _ = try writer.write("Upgrade: websocket\r\n");
    _ = try writer.write("Connection: upgrade\r\n");
    _ = try writer.write("Sec-WebSocket-Accept: ");
    _ = try writer.write(sec_ws_accept);
    _ = try writer.write("\r\n");
    _ = try writer.write("Server: WS Zig\r\n");
    _ = try writer.write("\r\n");

    try writer.flush();
}
