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

        _ = std.Thread.spawn(.{ .allocator = allocator }, handshake_handler, .{ allocator, socket }) catch |e| {
            std.debug.print("failed to spawn handshake handler thread {any}\n", .{e});
        };
    }
}

fn handshake_handler(alloc: std.mem.Allocator, socket: posix.socket_t) !void {
    const stream: std.net.Stream = .{ .handle = socket };
    defer posix.close(socket);

    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(&buffer);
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
        try write_response(socket, "404", "Not Found");
        return;
    }

    if (!std.mem.eql(u8, http_start_line.method, "GET")) {
        try write_response(socket, "405", "Method Not Allowed");
        return;
    }

    // Host header check
    _ = headers.get("HOST") orelse {
        try write_response(socket, "400", "Bad Request");
        return;
    };

    // Upgrade header check
    const upgrade_value = headers.get("UPGRADE") orelse {
        try write_response(socket, "400", "Bad Request");
        return;
    };
    if (!std.ascii.eqlIgnoreCase(upgrade_value, "websocket")) {
        try write_response(socket, "400", "Bad Request");
        return;
    }

    // Connection header check
    const conn_value = headers.get("CONNECTION") orelse {
        try write_response(socket, "400", "Bad Request");
        return;
    };
    if (!std.ascii.eqlIgnoreCase(conn_value, "Upgrade")) {
        try write_response(socket, "400", "Bad Request");
        return;
    }

    // Sec-WebSocket-Version header check
    const sec_ws_version_value = headers.get("SEC-WEBSOCKET-VERSION") orelse {
        try write_response(socket, "400", "Bad Request");
        return;
    };
    if (!std.mem.eql(u8, sec_ws_version_value, "13")) {
        try write_response(socket, "426", "Upgrade Required");
        return;
    }

    // Sec-WebSocket-Key header check
    const sec_ws_key_value = headers.get("SEC-WEBSOCKET-KEY") orelse {
        try write_response(socket, "400", "Bad Request");
        return;
    };
    const concat_ws_key = try std.fmt.allocPrint(alloc, "{s}{s}", .{sec_ws_key_value, WS_GUID});
    defer alloc.free(concat_ws_key);
    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(concat_ws_key);
    const sha1_ws_key = sha1.finalResult();
    var base64_buf: [128]u8 = undefined;
    const sec_ws_accept = std.base64.standard.Encoder.encode(&base64_buf, &sha1_ws_key);

    try write_ws_accept_response(socket, sec_ws_accept);

    try handle_ws(socket);
}

fn handle_ws(socket: posix.socket_t) !void {

}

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

fn write_response(socket: posix.socket_t, http_status: []const u8, http_status_desc: []const u8) !void {
    const stream: std.net.Stream = .{ .handle = socket };

    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(&buffer);

    std.debug.print("Sending HTTP response with status {s} {s}\n", .{ http_status, http_status_desc });

    _ = try writer.interface.write("HTTP/1.1 ");
    _ = try writer.interface.write(http_status);
    _ = try writer.interface.write(" ");
    _ = try writer.interface.write(http_status_desc);
    _ = try writer.interface.write("\r\n");

    _ = try writer.interface.write("Content-Length: 0\r\n");
    _ = try writer.interface.write("Server: WS Zig\r\n");
    _ = try writer.interface.write("\r\n");

    try writer.interface.flush();
}

fn write_ws_accept_response(socket: posix.socket_t, sec_ws_accept: []const u8) !void {
    const stream: std.net.Stream = .{ .handle = socket };

    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(&buffer);

    std.debug.print("Sending HTTP response 101 Switching Protocols with Sec-WebSocket-Accept '{s}'\n", .{sec_ws_accept});

    _ = try writer.interface.write("HTTP/1.1 101 Switching Protocols\r\n");
    _ = try writer.interface.write("Upgrade: websocket\r\n");
    _ = try writer.interface.write("Connection: upgrade\r\n");
    _ = try writer.interface.write("Sec-WebSocket-Accept: ");
    _ = try writer.interface.write(sec_ws_accept);
    _ = try writer.interface.write("\r\n");
    _ = try writer.interface.write("Server: WS Zig\r\n");
    _ = try writer.interface.write("\r\n");

    try writer.interface.flush();
}
