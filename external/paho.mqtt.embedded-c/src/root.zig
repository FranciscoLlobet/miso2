//! Pure-Zig protocol wrapper over the Paho MQTT Embedded-C (`MQTTPacket`) C library.
//!
//! This package is RTOS-agnostic and allocation-free: all serialization and
//! deserialization routines operate on caller-provided byte slices.
const std = @import("std");

pub const c = @import("c.zig").c;

pub const MQTTTransport = c.MQTTTransport;
pub const MQTTString = c.MQTTString;
pub const MQTTLenString = c.MQTTLenString;

/// Default MQTT keep-alive interval in seconds.
pub const default_keep_alive_s: u16 = 60;
pub const keepAliveInterval_s: u16 = default_keep_alive_s;

/// MQTT OK return code used internally to check `MQTTPacket` C return values.
const mqtt_ok: c_int = 1;

/// Message types from `MQTTPacket`.
pub const msgTypes = enum(c_int) {
    err_msg = -1,
    try_again = 0,
    connect = c.CONNECT,
    connack = c.CONNACK,
    publish = c.PUBLISH,
    puback = c.PUBACK,
    pubrec = c.PUBREC,
    pubrel = c.PUBREL,
    pubcomp = c.PUBCOMP,
    subscribe = c.SUBSCRIBE,
    suback = c.SUBACK,
    unsubscribe = c.UNSUBSCRIBE,
    unsuback = c.UNSUBACK,
    pingreq = c.PINGREQ,
    pingresp = c.PINGRESP,
    disconnect = c.DISCONNECT,
};
pub const MsgType = msgTypes;

/// MQTT protocol and codec error codes.
pub const mqtt_error = error{
    packetlen,
    enqueue_failed,
    dequeue_failed,
    connect_failed,
    send_failed,
    connack_failed,
    parse_failed,
    publish_parse_failed,
    subscribe_qos_topic_count_mismatch,
    qos_not_supported,
    qos_packet_not_found,
    pubrel_packet_not_found,
    qos_packet_timeout,
};
pub const MqttError = mqtt_error;

/// MQTT String initializer.
const MQTTString_initializer = MQTTString{
    .cstring = null,
    .lenstring = .{
        .len = 0,
        .data = null,
    },
};

/// Manually translated `MQTTPacket_willOptions_initializer`.
const MQTTPacket_willOptions_initializer = c.MQTTPacket_willOptions{
    .struct_id = [_]u8{ 'M', 'Q', 'T', 'W' },
    .struct_version = 0,
    .topicName = MQTTString_initializer,
    .message = MQTTString_initializer,
    .retained = 0,
    .qos = 0,
};

/// Manually translated `MQTTPacket_connectData_initializer`.
const MQTTPacket_connectData_initializer = c.MQTTPacket_connectData{
    .struct_id = [_]u8{ 'M', 'Q', 'T', 'C' },
    .struct_version = 0,
    .MQTTVersion = 4,
    .clientID = MQTTString_initializer,
    .keepAliveInterval = default_keep_alive_s,
    .cleansession = 1,
    .willFlag = 0,
    .will = MQTTPacket_willOptions_initializer,
    .username = MQTTString_initializer,
    .password = MQTTString_initializer,
};

/// Initialize an `MQTTString` from a Zig byte slice (works at comptime).
pub inline fn initMQTTString(data: ?[]const u8) MQTTString {
    if (data) |val| {
        return MQTTString{
            .cstring = null,
            .lenstring = .{
                .len = @intCast(val.len),
                .data = @constCast(val.ptr),
            },
        };
    } else {
        return MQTTString_initializer;
    }
}

/// Convert an `MQTTString` to a Zig byte slice. Returns an empty slice when unset/empty.
pub inline fn getMQTTString(data: MQTTString) []u8 {
    if (data.cstring) |cstring| {
        return std.mem.span(@as([*:0]u8, @ptrCast(cstring)));
    } else if ((data.lenstring.data != null) and (data.lenstring.len > 0)) {
        return data.lenstring.data[0..@intCast(data.lenstring.len)];
    } else {
        return &.{};
    }
}

/// MQTT Quality of Service levels.
pub const QoS = enum(c_int) {
    qos0 = 0,
    qos1 = 1,
    qos2 = 2,

    pub fn fromInt(x: c_int) mqtt_error!QoS {
        return switch (x) {
            0 => .qos0,
            1 => .qos1,
            2 => .qos2,
            else => mqtt_error.qos_not_supported,
        };
    }
};

/// Options for building an MQTT `CONNECT` packet.
pub const ConnectOptions = struct {
    client_id: []const u8,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    keep_alive_s: u16 = default_keep_alive_s,
    clean_session: bool = true,
    mqtt_version: u8 = 4,
};

/// Deserialized MQTT `PUBLISH` packet view (slices borrow the RX buffer).
pub const publish_response = struct {
    packetId: u16,
    qos: QoS,
    dup: bool,
    retained: bool,
    topic: []u8,
    payload: []u8,
};

/// Result of a non-blocking packet read via `PacketReader.read`.
pub const ReadResult = struct {
    msg_type: msgTypes,
    len: usize,
};

/// Stateful wrapper around Paho's `MQTTTransport` and `MQTTPacket_readnb`.
/// Isolates the C transport callback (`callconv(.c)`) from upper layers.
pub fn PacketReader(comptime ConnectionType: type) type {
    return struct {
        const Self = @This();

        transport: MQTTTransport = .{
            .getfn = getFn,
            .sck = null,
            .multiplier = 0,
            .rem_len = 0,
            .len = 0,
            .state = 0,
        },

        pub fn init(conn: *ConnectionType) Self {
            return .{
                .transport = .{
                    .getfn = getFn,
                    .sck = @ptrCast(conn),
                    .multiplier = 0,
                    .rem_len = 0,
                    .len = 0,
                    .state = 0,
                },
            };
        }

        pub fn bind(self: *Self, conn: *ConnectionType) void {
            self.transport = .{
                .getfn = getFn,
                .sck = @ptrCast(conn),
                .multiplier = 0,
                .rem_len = 0,
                .len = 0,
                .state = 0,
            };
        }

        pub fn reset(self: *Self) void {
            self.transport.multiplier = 0;
            self.transport.rem_len = 0;
            self.transport.len = 0;
            self.transport.state = 0;
        }

        /// Transport callback invoked by `MQTTPacket_readnb`.
        fn getFn(ptr: ?*anyopaque, buf: [*c]u8, buf_len: c_int) callconv(.c) c_int {
            const conn: *ConnectionType = @ptrCast(@alignCast(ptr));
            const ret = conn.recieve(buf[0..@intCast(buf_len)]) catch {
                return @intFromEnum(msgTypes.err_msg);
            };
            return @intCast(ret.len);
        }

        /// Read a single MQTT packet into `buffer` using `MQTTPacket_readnb`.
        pub fn read(self: *Self, buffer: []u8) ReadResult {
            self.transport.state = 0;
            const raw_rc = c.MQTTPacket_readnb(
                @ptrCast(&buffer[0]),
                @intCast(buffer.len),
                &self.transport,
            );
            const pkt_len: usize = if (raw_rc > 0 and self.transport.len > 0)
                @intCast(self.transport.len)
            else
                0;
            return .{
                .msg_type = @enumFromInt(raw_rc),
                .len = pkt_len,
            };
        }
    };
}

/// MQTT packet deserialization routines.
pub const deserialize = struct {
    /// Deserialize a `PUBLISH` packet from `buffer` into a `publish_response`.
    pub fn publish(buffer: []const u8) mqtt_error!publish_response {
        var topicName = MQTTString_initializer;
        var payload: [*c]u8 = undefined;
        var payloadLen: isize = undefined;
        var packetId: u16 = 0;
        var retained: u8 = undefined;
        var dup: u8 = undefined;
        var qos: c_int = undefined;

        if (mqtt_ok != c.MQTTDeserialize_publish(
            &dup,
            &qos,
            &retained,
            &packetId,
            &topicName,
            &payload,
            &payloadLen,
            @constCast(buffer.ptr),
            @intCast(buffer.len),
        )) {
            return mqtt_error.parse_failed;
        }

        const retQos = try QoS.fromInt(qos);

        return publish_response{
            .packetId = packetId,
            .qos = retQos,
            .dup = dup != 0,
            .retained = retained != 0,
            .topic = getMQTTString(topicName),
            .payload = if (payload != null and payloadLen > 0)
                payload[0..@intCast(payloadLen)]
            else
                &.{},
        };
    }

    pub fn puback(buffer: []const u8) mqtt_error!struct { packetId: u16, dup: bool } {
        var packetId: u16 = undefined;
        var dup: u8 = undefined;
        var packetType: u8 = undefined;

        if (mqtt_ok != c.MQTTDeserialize_ack(
            &packetType,
            &dup,
            &packetId,
            @constCast(buffer.ptr),
            @intCast(buffer.len),
        )) {
            return mqtt_error.parse_failed;
        }
        if (packetType != c.PUBACK) {
            return mqtt_error.parse_failed;
        }
        return .{
            .packetId = packetId,
            .dup = dup != 0,
        };
    }

    /// Deserialize a `PUBREL` packet from `buffer`.
    pub fn pubrel(buffer: []const u8) mqtt_error!struct { packetId: u16, dup: bool } {
        var packetId: u16 = undefined;
        var dup: u8 = undefined;
        var packetType: u8 = undefined;

        if (mqtt_ok != c.MQTTDeserialize_ack(
            &packetType,
            &dup,
            &packetId,
            @constCast(buffer.ptr),
            @intCast(buffer.len),
        )) {
            return mqtt_error.parse_failed;
        }
        if (packetType != c.PUBREL) {
            return mqtt_error.parse_failed;
        }
        return .{
            .packetId = packetId,
            .dup = dup != 0,
        };
    }

    /// Deserialize a `PUBREC` packet from `buffer`.
    pub fn pubrec(buffer: []const u8) mqtt_error!u16 {
        var packetId: u16 = undefined;
        var dup: u8 = undefined;
        var packetType: u8 = undefined;

        if (mqtt_ok != c.MQTTDeserialize_ack(
            &packetType,
            &dup,
            &packetId,
            @constCast(buffer.ptr),
            @intCast(buffer.len),
        )) {
            return mqtt_error.parse_failed;
        }
        if (packetType != c.PUBREC) {
            return mqtt_error.parse_failed;
        }

        return packetId;
    }

    /// Deserialize a `PUBCOMP` packet from `buffer`.
    pub fn pubcomp(buffer: []const u8) mqtt_error!u16 {
        var packetId: u16 = undefined;
        var dup: u8 = undefined;
        var packetType: u8 = undefined;

        if (mqtt_ok != c.MQTTDeserialize_ack(
            &packetType,
            &dup,
            &packetId,
            @constCast(buffer.ptr),
            @intCast(buffer.len),
        )) {
            return mqtt_error.parse_failed;
        }
        if (packetType != c.PUBCOMP) {
            return mqtt_error.parse_failed;
        }

        return packetId;
    }

    /// Deserialize a `SUBACK` packet from `buffer`.
    pub fn suback(buffer: []const u8, qos: []QoS) mqtt_error!struct {
        packetId: u16,
        qos: []QoS,
    } {
        var packetId: u16 = undefined;
        var count: c_int = 0;

        if (mqtt_ok != c.MQTTDeserialize_suback(
            &packetId,
            @intCast(qos.len),
            &count,
            @ptrCast(qos.ptr),
            @constCast(buffer.ptr),
            @intCast(buffer.len),
        )) {
            return mqtt_error.parse_failed;
        }
        return .{
            .packetId = packetId,
            .qos = qos[0..@as(usize, @intCast(count))],
        };
    }

    /// Deserialize an `UNSUBACK` packet from `buffer`.
    pub fn unsuback(buffer: []const u8) mqtt_error!u16 {
        var packetId: u16 = undefined;

        if (mqtt_ok != c.MQTTDeserialize_unsuback(
            &packetId,
            @constCast(buffer.ptr),
            @intCast(buffer.len),
        )) {
            return mqtt_error.parse_failed;
        }
        return packetId;
    }

    /// Deserialize and validate a `CONNACK` packet.
    pub fn connack(buffer: []const u8) mqtt_error!void {
        var sessionPresent: u8 = undefined;
        var connack_rc: u8 = undefined;

        if (mqtt_ok == c.MQTTDeserialize_connack(
            &sessionPresent,
            &connack_rc,
            @ptrCast(@constCast(&buffer[0])),
            @intCast(buffer.len),
        )) {
            if (connack_rc != c.MQTT_CONNECTION_ACCEPTED) {
                return mqtt_error.connack_failed;
            }
        } else {
            return mqtt_error.parse_failed;
        }
    }
};

/// MQTT packet serialization routines.
pub const serialize = struct {
    /// Validate `MQTTSerialize_*` return length and return the populated prefix of `workBuffer`.
    fn serializeCheck(
        workBuffer: []u8,
        packetLen: isize,
    ) mqtt_error![]u8 {
        if (packetLen <= 0) {
            return mqtt_error.packetlen;
        } else if (packetLen > workBuffer.len) {
            return mqtt_error.packetlen;
        } else {
            return workBuffer[0..@intCast(packetLen)];
        }
    }

    /// Serialize an MQTT `CONNECT` packet using `options`.
    pub fn connect(
        workBuffer: []u8,
        options: ConnectOptions,
    ) mqtt_error!struct {
        packetBuffer: []u8,
        packetId: ?u16,
    } {
        var connectPacket = MQTTPacket_connectData_initializer;

        connectPacket.MQTTVersion = options.mqtt_version;
        connectPacket.clientID = initMQTTString(options.client_id);
        connectPacket.username = initMQTTString(options.username);
        connectPacket.password = initMQTTString(options.password);
        connectPacket.keepAliveInterval = options.keep_alive_s;
        connectPacket.cleansession = @intFromBool(options.clean_session);

        return .{
            .packetBuffer = try serializeCheck(
                workBuffer,
                c.MQTTSerialize_connect(
                    @ptrCast(&workBuffer[0]),
                    @intCast(workBuffer.len),
                    &connectPacket,
                ),
            ),
            .packetId = null,
        };
    }

    /// Serialize a `PUBACK` packet.
    pub fn puback(
        workBuffer: []u8,
        packetId: u16,
    ) mqtt_error![]u8 {
        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_puback(
                @ptrCast(&workBuffer[0]),
                @intCast(workBuffer.len),
                packetId,
            ),
        );
    }

    /// Serialize a `PUBREC` packet.
    pub fn pubrec(
        workBuffer: []u8,
        packetId: u16,
    ) mqtt_error![]u8 {
        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_ack(
                @ptrCast(&workBuffer[0]),
                @intCast(workBuffer.len),
                c.PUBREC,
                0,
                packetId,
            ),
        );
    }

    /// Serialize a `PUBCOMP` packet.
    pub fn pubcomp(
        workBuffer: []u8,
        packetId: u16,
    ) mqtt_error![]u8 {
        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_pubcomp(
                @ptrCast(&workBuffer[0]),
                @intCast(workBuffer.len),
                packetId,
            ),
        );
    }

    /// Serialize a `PUBREL` packet.
    pub fn pubrel(
        workBuffer: []u8,
        packetId: u16,
        dup: bool,
    ) mqtt_error![]u8 {
        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_pubrel(
                @ptrCast(&workBuffer[0]),
                @intCast(workBuffer.len),
                @intFromBool(dup),
                packetId,
            ),
        );
    }

    /// Serialize a `SUBSCRIBE` packet (`topicFilter` and `qos` must have equal length).
    pub fn subscribe(
        workBuffer: []u8,
        packetId: u16,
        topicFilter: []MQTTString,
        qos: []QoS,
    ) mqtt_error![]u8 {
        const count = if (topicFilter.len == qos.len) topicFilter.len else return mqtt_error.subscribe_qos_topic_count_mismatch;
        const dup: u8 = 0;

        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_subscribe(
                @ptrCast(&workBuffer[0]),
                @intCast(workBuffer.len),
                dup,
                packetId,
                @intCast(count),
                topicFilter.ptr,
                @ptrCast(qos.ptr),
            ),
        );
    }

    /// Serialize an `UNSUBSCRIBE` packet.
    pub fn unsubscribe(
        workBuffer: []u8,
        packetId: u16,
        topicFilter: []MQTTString,
    ) mqtt_error![]u8 {
        const dup: u8 = 0;

        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_unsubscribe(
                @ptrCast(&workBuffer[0]),
                @intCast(workBuffer.len),
                dup,
                packetId,
                @intCast(topicFilter.len),
                topicFilter.ptr,
            ),
        );
    }

    /// Serialize a `PINGREQ` packet.
    pub fn ping(
        workBuffer: []u8,
    ) mqtt_error![]u8 {
        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_pingreq(
                @ptrCast(&workBuffer[0]),
                @intCast(workBuffer.len),
            ),
        );
    }

    /// Serialize a `DISCONNECT` packet.
    pub fn disconnect(
        workBuffer: []u8,
    ) mqtt_error![]u8 {
        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_disconnect(
                @ptrCast(&workBuffer[0]),
                @intCast(workBuffer.len),
            ),
        );
    }

    /// Serialize a `PUBLISH` packet.
    pub fn publish(
        workBuffer: []u8,
        topic: []const u8,
        payload: []const u8,
        qos: QoS,
        dup: bool,
        retain: bool,
        packetId: u16,
    ) mqtt_error![]u8 {
        const topic_name = initMQTTString(topic);

        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_publish(
                &workBuffer[0],
                @intCast(workBuffer.len),
                @intFromBool(dup),
                @intFromEnum(qos),
                @intFromBool(retain),
                packetId,
                topic_name,
                @constCast(payload.ptr),
                @intCast(payload.len),
            ),
        );
    }
};
