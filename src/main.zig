const std = @import("std");
const posix = std.posix;
const websocket_zig = @import("websocket_zig");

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

    var buffer: [4096]u8 = undefined;
    var reader = stream.reader(&buffer);
    const reader_int = &reader.file_reader.interface;

    while (std.mem.indexOf(u8, reader_int.buffer[0..reader_int.end], "\r\n\r\n") == null) {
        try reader_int.fillMore();
    }

    // NOTE: -4 to remove \r\n\r\n
    const packet = reader_int.buffer[0..reader_int.end-4];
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
    defer headers.deinit();
    while (it.next()) |line| {
        std.debug.print("{s}\n", .{line});
        const header = parse_header(line) catch {
            std.debug.print("Error parsing headers\n", .{});
            return;
        };
        std.debug.print("Key: {s}, Value: {s}\n", .{ header.key, header.value });

        // NOTE: header key are case-insensitive but we will ignore this
        try headers.put(header.key, header.value);
    }

    if (!std.mem.eql(u8, http_start_line.method, "GET")) {
        try write_response(socket, "405", "Method Not Allowed");
        return;
    }

    if (!std.mem.eql(u8, http_start_line.target, "/ws")) {
        try write_response(socket, "404", "Not Found");
        return;
    }

    // Upgrade header check
    const upgrade_value = headers.get("Upgrade") orelse {
        try write_response(socket, "400", "Bad Request");
        return;
    };
    if (!std.mem.eql(u8, upgrade_value, "websocket")) {
        try write_response(socket, "400", "Bad Request");
        return;
    }

    // Connection header check
    const conn_value = headers.get("Connection") orelse {
        try write_response(socket, "400", "Bad Request");
        return;
    };
    if (!std.mem.eql(u8, conn_value, "Upgrade")) {
        try write_response(socket, "400", "Bad Request");
        return;
    }

    // Sec-WebSocket-Key header check
    const sec_ws_key_value = headers.get("Sec-WebSocket-Key") orelse {
        try write_response(socket, "400", "Bad Request");
        return;
    };
    _ = sec_ws_key_value;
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
