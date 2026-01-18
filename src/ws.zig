const std = @import("std");

const WebSocketFrame = packed struct {
    len: u7, // LSB
    mask: u1,
    opcode: u4,
    rsv3: u1,
    rsv2: u1,
    rsv1: u1,
    fin: u1, // MSB bit 0 of the frame
};

pub fn handle_ws(alloc: std.mem.Allocator, reader: *std.io.Reader, writer: *std.io.Writer) !void {
    ws_loop: while (true) {
        std.debug.print("Waiting for WS frame\n", .{});
        const frame: WebSocketFrame = try reader.takeStruct(WebSocketFrame, .big);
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

        std.debug.print("PAYLOAD_LEN: {d}\n", .{payload_len});

        var mask: ?[]u8 = null;
        if (frame.mask == 1) {
            mask = try reader.take(4);
            std.debug.print("MASK: {d}, {d}, {d}, {d}\n", .{mask.?[0], mask.?[1], mask.?[2], mask.?[3]});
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

        if (frame.fin == 0) {
            // NOTE: does not handle fragmentation
            unreachable;
        }

        switch (frame.opcode) {
            0x0 => {
                std.debug.print("Continuation frame\n", .{});
            },
            0x1 => {
                std.debug.print("Text: {s}\n", .{payload});
                try handle_message(writer, payload);
            },
            0x2 => {
                std.debug.print("Binary frame: [", .{});
                for (payload) |byte| {
                    std.debug.print("{d},", .{byte});
                }
                std.debug.print("]\n", .{});
            },
            0x3...0x7 => {
                std.debug.print("Non control frame undefined ({d})\n", .{frame.opcode});
            },
            0x8 => {
                std.debug.print("Close frame\n", .{});
                break :ws_loop;
            },
            0x9 => {
                std.debug.print("Ping\n", .{});
                try handle_ping(writer, payload);
            },
            0xA => {
                std.debug.print("Pong\n", .{});
            },
            0xB...0xF => {
                std.debug.print("Control frame undefined ({d})\n", .{frame.opcode});
            }
        }
    }
}

fn handle_ping(writer: *std.io.Writer, app_data: []u8) !void {
    std.debug.print("Sending Pong\n", .{});
    const len = switch (app_data.len) {
        0...125 => app_data.len,
        126...65536 => 126,
        else => 127
    };
    // PONG
    const frame: WebSocketFrame = .{
        .fin = 1,
        .rsv1 = 0,
        .rsv2 = 0,
        .rsv3 = 0,
        .opcode = 0xA,
        .mask = 0,
        .len = @intCast(len)
    };
    try writer.writeStruct(frame, .big);
    if (len == 126) {
        try writer.writeInt(u16, @intCast(app_data.len), .little);
    } else if (len == 127) {
        try writer.writeInt(u64, app_data.len, .little);
    }
    // NOTE: no mask
    _ = try writer.write(app_data);
    try writer.flush();
}

fn handle_message(writer: *std.io.Writer, app_data: []u8) !void {
    std.debug.print("Sending back same message\n", .{});
    const len = switch (app_data.len) {
        0...125 => app_data.len,
        126...65536 => 126,
        else => 127
    };
    // PONG
    const frame: WebSocketFrame = .{
        .fin = 1,
        .rsv1 = 0,
        .rsv2 = 0,
        .rsv3 = 0,
        .opcode = 0x1,
        .mask = 0,
        .len = @intCast(len)
    };
    try writer.writeStruct(frame, .big);
    if (len == 126) {
        try writer.writeInt(u16, @intCast(app_data.len), .little);
    } else if (len == 127) {
        try writer.writeInt(u64, app_data.len, .little);
    }
    // NOTE: no mask
    _ = try writer.write(app_data);
    try writer.flush();
}

