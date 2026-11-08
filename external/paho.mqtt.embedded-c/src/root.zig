//! By convention, root.zig is the root source file when making a package.
const std = @import("std");
const rtx = @import("cmsis_rtx");

const c = @import("c.zig").c;

const MQTTTransport = c.MQTTTransport;
const MQTTString = c.MQTTString;
const MQTTLenString = c.MQTTLenString;

/// MQTT OK return code
/// Used internally to check the return code of the MQTTPacket functions
const mqtt_ok: c_int = 1;

/// Message types from MQTTPacket
const msgTypes = enum(c_int) {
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

//// Mqtt Error codes
pub const mqtt_error = error{
    packetlen,
    enqueue_failed,
    dequeue_failed,
    connect_failed,
    send_failed,
    connack_failed,
    parse_failed,
    publish_parse_failed,
    subscribe_qos_topic_count_mismatch, // The number of topics and qos do not match
    qos_not_supported,

    qos_packet_not_found,
    pubrel_packet_not_found,
    qos_packet_timeout,
};

/// MQTT String initializer
const MQTTString_initializer = MQTTString{
    .cstring = null,
    .lenstring = .{
        .len = 0,
        .data = null,
    },
};

/// Manually translated initializer
const MQTTPacket_willOptions_initializer = c.MQTTPacket_willOptions{
    .struct_id = [_]u8{ 'M', 'Q', 'T', 'W' },
    .struct_version = 0,
    .topicName = MQTTString_initializer,
    .message = MQTTString_initializer,
    .retained = 0,
    .qos = 0,
};

/// Manually translated initializer
const MQTTPacket_connectData_initializer = c.MQTTPacket_connectData{
    .struct_id = [_]u8{ 'M', 'Q', 'T', 'C' },
    .struct_version = 0,
    .MQTTVersion = 4,
    .clientID = MQTTString_initializer,
    .keepAliveInterval = 0,
    .cleansession = 1,
    .willFlag = 0,
    .will = MQTTPacket_willOptions_initializer,
    .username = MQTTString_initializer,
    .password = MQTTString_initializer,
};

/// Init a MQTT String using slice.
/// Has been tested in comptime
inline fn initMQTTString(data: ?[]const u8) MQTTString {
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

/// Get MQTT String as slice
inline fn getMQTTString(data: MQTTString) []u8 {
    if (data.cstring) |cstring| {
        return std.mem.span(@as([*:0]u8, @ptrCast(cstring)));
    } else if ((data.lenstring.data != null) and (data.lenstring.len > 0)) {
        return data.lenstring.data[0..@intCast(data.lenstring.len)];
    } else {
        return undefined;
    }
}

/// Quality of Service
pub const QoS = enum(c_int) {
    qos0 = 0,
    qos1 = 1,
    qos2 = 2,

    fn fromInt(x: c_int) !QoS {
        return switch (x) {
            0 => .qos0,
            1 => .qos1,
            2 => .qos2,
            else => mqtt_error.qos_not_supported,
        };
    }
};

pub const publish_response = struct {
    packetId: u16,
    qos: QoS,
    dup: bool,
    retained: bool,
    topic: []u8,
    payload: []u8,
};

/// Deserialization methods
const deserialize = struct {
    /// Deserialize a publish packet from buffer and converts it into a `publish_response`
    fn publish(buffer: []const u8) mqtt_error!publish_response {
        var topicName = MQTTString_initializer;
        var payload: [*c]u8 = undefined;
        var payloadLen: isize = undefined;
        var packetId: u16 = 0;
        var retained: u8 = undefined;
        var dup: u8 = undefined;
        var qos: c_int = undefined;

        if (mqtt_ok != c.MQTTDeserialize_publish(&dup, &qos, &retained, &packetId, &topicName, &payload, &payloadLen, @constCast(buffer.ptr), @intCast(buffer.len))) {
            return mqtt_error.parse_failed;
        }

        const retQos = try QoS.fromInt(qos);

        return publish_response{
            .packetId = packetId,
            .qos = retQos,
            .dup = (if (dup == 0) false else true),
            .retained = (if (retained == 0) false else true),
            .topic = getMQTTString(topicName),
            .payload = payload[0..@intCast(payloadLen)],
        };
    }

    fn puback(buffer: []const u8) mqtt_error!struct { packetId: u16, dup: bool } {
        var packetId: u16 = undefined;
        var dup: u8 = undefined;
        var packetType: u8 = undefined;

        if (mqtt_ok != c.MQTTDeserialize_ack(&packetType, &dup, &packetId, @constCast(buffer.ptr), @intCast(buffer.len))) {
            return mqtt_error.parse_failed;
        }
        if (packetType != c.PUBACK) {
            return mqtt_error.parse_failed; // Not actually a puback when expected
        }
        return .{
            .packetId = packetId,
            .dup = (if (dup == 0) false else true),
        };
    }

    /// Deserialize a pubrel packet from buffer
    fn pubrel(buffer: []const u8) mqtt_error!struct { packetId: u16, dup: bool } {
        var packetId: u16 = undefined;
        var dup: u8 = undefined;
        var packetType: u8 = undefined;

        if (mqtt_ok != c.MQTTDeserialize_ack(&packetType, &dup, &packetId, @constCast(buffer.ptr), @intCast(buffer.len))) {
            return mqtt_error.parse_failed;
        }
        if (packetType != c.PUBREL) {
            return mqtt_error.parse_failed; // Not actually a pubrel when expected
        }
        return .{
            .packetId = packetId,
            .dup = (if (dup == 0) false else true),
        };
    }

    /// Deserialize a pubrec packet from buffer
    fn pubrec(buffer: []const u8) mqtt_error!u16 {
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
            return mqtt_error.parse_failed; // Not actually a pubrec when expected
        }

        return packetId;
    }

    /// Deserialize a pubcomp packet from buffer
    fn pubcomp(buffer: []const u8) mqtt_error!u16 {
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
            return mqtt_error.parse_failed; // Not actually a pubcomp when expected
        }

        return packetId;
    }

    /// Deserialize a suback packet from buffer
    fn suback(buffer: []const u8, qos: []QoS) mqtt_error!struct {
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

    /// Process the connack packet
    fn connack(buffer: []u8) mqtt_error!void {
        var sessionPresent: u8 = undefined;
        var connack_rc: u8 = undefined;

        if (mqtt_ok == c.MQTTDeserialize_connack(
            &sessionPresent,
            &connack_rc,
            @ptrCast(&buffer[0]),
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

const sendToQueueFn = *const fn (buffer: []u8, packetId: ?u16) u16;

const serialize = struct {
    /// Check the output of the MQTTSerialize_xyz functions for error returns and avoids buffer overflows
    /// Returns a slice of the workBuffer
    fn serializeCheck(
        workBuffer: []u8,
        packetLen: isize,
    ) mqtt_error![]u8 {
        if (packetLen <= 0) {
            return mqtt_error.packetlen; // Could not serialize packet
        } else if (packetLen > workBuffer.len) {
            return mqtt_error.packetlen; // Packet too big fow workBuffer
        } else {
            return workBuffer[0..@intCast(packetLen)];
        }
    }

    /// Prepare a connect packet
    fn connect(
        workBuffer: []u8,
        clientID: []const u8,
        username: ?[]const u8,
        password: ?[]const u8,
    ) mqtt_error!struct {
        packetBuffer: []u8,
        packetId: ?u16,
    } {
        var connectPacket = MQTTPacket_connectData_initializer;

        connectPacket.clientID = initMQTTString(clientID);
        connectPacket.username = initMQTTString(username);
        connectPacket.password = initMQTTString(password);

        connectPacket.keepAliveInterval = 400;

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

    /// Prepare the puback packet and sends to TX Queue
    fn puback(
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

    /// Prepare the pubrec packet and sends to TX Queue
    fn pubrec(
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

    /// Prepare the pubcomp packet and sends to TX Queue
    fn pubcomp(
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

    /// Prepare the `pubrel` packet and sends to TX Queue
    fn pubrel(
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

    /// Prepare the subscribe packet and sends to TX Queue
    /// Both topicFilter and qos must have the same length
    fn subscribe(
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

    /// Prepare a ping packet and sends to TX Queue
    fn ping(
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

    /// prepare a disconnect packet and sends to TX Queue
    fn disconnect(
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

    /// Prepare a publish packet and sends to TX Queue
    pub fn publish(
        workBuffer: []u8,
        topic: []const u8,
        payload: []const u8,
        qos: QoS,
        dup: bool,
        packetId: u16,
    ) mqtt_error![]u8 {
        const topic_name = initMQTTString(topic);
        const retain: u8 = 0;

        return serializeCheck(
            workBuffer,
            c.MQTTSerialize_publish(
                &workBuffer[0],
                @intCast(workBuffer.len),
                if (dup) 1 else 0,
                @intFromEnum(qos),
                retain,
                packetId,
                topic_name,
                @constCast(payload.ptr),
                @intCast(payload.len),
            ),
        );
    }
};

// =========================================================================
// Static Memory Pool Types & Client Pool Manager
// =========================================================================

/// Fixed buffer size for small MQTT control packets
/// (PINGREQ = 2B, DISCONNECT = 2B, PUBACK/PUBREC/PUBREL/PUBCOMP = 4B).
pub const control_packet_size: usize = 8;

/// Small control packet block allocated from the control packet pool.
pub const ControlPacket = struct {
    buf: [control_packet_size]u8 = undefined,
    len: u8 = 0,

    pub inline fn slice(self: *@This()) []u8 {
        return self.buf[0..self.len];
    }
};

/// Large outbound packet block (`CONNECT`, `SUBSCRIBE`, `UNSUBSCRIBE`, `PUBLISH`).
/// Retained in flight when `qos != .qos0` until `PUBACK` or `PUBREC` is received.
pub fn TxPacket(comptime max_tx_size: usize) type {
    return struct {
        buf: [max_tx_size]u8 = undefined,
        len: usize = 0,
        packetId: ?u16 = null,
        qos: QoS = .qos0,

        pub inline fn slice(self: *@This()) []u8 {
            return self.buf[0..self.len];
        }
    };
}

/// Lifecycle state of an in-flight QoS 1 or QoS 2 transaction.
pub const QosSlotState = enum(u8) {
    /// Outbound QoS 1 PUBLISH sent, waiting for PUBACK (`tx_packet` retained).
    wait_puback,
    /// Outbound QoS 2 PUBLISH sent, waiting for PUBREC (`tx_packet` retained).
    wait_pubrec,
    /// Outbound QoS 2 PUBREC received and PUBREL sent, waiting for PUBCOMP (`tx_packet` freed).
    wait_pubcomp,
    /// Inbound QoS 2 PUBLISH received and PUBREC sent, waiting for PUBREL.
    rx_wait_pubrel,
};

/// Metadata block tracking an in-flight QoS 1/2 packet ID and retransmission timer.
pub fn QosSlot(comptime TxPacketType: type) type {
    return struct {
        packetId: u16,
        timestamp_ms: u32,
        retries: u8 = 0,
        state: QosSlotState,
        tx_packet: ?*TxPacketType = null,
    };
}

/// Inbound `PUBLISH` block holding both the raw packet bytes and the zero-copy
/// `publish_response` slices (`topic` and `payload` point into `raw_buf`).
pub fn RxPublishPacket(comptime max_rx_size: usize) type {
    return struct {
        response: publish_response = undefined,
        len: usize = 0,
        raw_buf: [max_rx_size]u8 = undefined,

        pub inline fn slice(self: *@This()) []u8 {
            return self.raw_buf[0..self.len];
        }
    };
}

/// Compile-time configuration for MQTT static memory pools.
pub const MqttPoolConfig = struct {
    /// Number of small control packet blocks (`PINGREQ`, `DISCONNECT`, `PUBACK`, `PUBREC`, `PUBREL`, `PUBCOMP`).
    control_pool_count: usize = 8,
    /// Maximum size in bytes of an outbound `CONNECT`, `SUBSCRIBE`, or `PUBLISH` frame.
    tx_packet_size: usize = 512,
    /// Number of outbound frame blocks in the TX pool.
    tx_pool_count: usize = 4,
    /// Number of in-flight QoS 1/2 state tracking blocks.
    qos_pool_count: usize = 4,
    /// Maximum size in bytes of an inbound `PUBLISH` frame.
    rx_packet_size: usize = 512,
    /// Number of inbound `PUBLISH` blocks for zero-copy dispatch.
    rx_pool_count: usize = 4,
};

/// Static memory pools for an MQTT client instance.
pub fn MqttPools(comptime name: []const u8, comptime config: MqttPoolConfig) type {
    return struct {
        pub const ControlPacketType = ControlPacket;
        pub const TxPacketType = TxPacket(config.tx_packet_size);
        pub const QosSlotType = QosSlot(TxPacketType);
        pub const RxPublishType = RxPublishPacket(config.rx_packet_size);

        pub const ControlPoolType = rtx.StaticMemoryPool(
            ControlPacketType,
            config.control_pool_count,
            name ++ "_ctrl_mp",
        );
        pub const TxPoolType = rtx.StaticMemoryPool(
            TxPacketType,
            config.tx_pool_count,
            name ++ "_tx_mp",
        );
        pub const QosPoolType = rtx.StaticMemoryPool(
            QosSlotType,
            config.qos_pool_count,
            name ++ "_qos_mp",
        );
        pub const RxPoolType = rtx.StaticMemoryPool(
            RxPublishType,
            config.rx_pool_count,
            name ++ "_rx_mp",
        );

        /// 1. Small control packet pool (`PINGREQ`, `DISCONNECT`, `PUBACK`, `PUBREC`, `PUBREL`, `PUBCOMP`).
        control_pool: ControlPoolType = undefined,

        /// 2. Outbound payload packet pool (`CONNECT`, `SUBSCRIBE`, `PUBLISH`).
        tx_pool: TxPoolType = undefined,

        /// 3. In-flight QoS 1/2 & `PUBREL` state tracking pool.
        qos_pool: QosPoolType = undefined,

        /// 4. Inbound `PUBLISH` packet pool for zero-copy deserialization.
        rx_pool: RxPoolType = undefined,

        pub fn default() @This() {
            return .{
                .control_pool = ControlPoolType.default(),
                .tx_pool = TxPoolType.default(),
                .qos_pool = QosPoolType.default(),
                .rx_pool = RxPoolType.default(),
            };
        }

        /// Initialize all static memory pools.
        pub fn init(self: *@This(), attr_bits: u32) rtx.osError!void {
            try self.control_pool.new(attr_bits);
            errdefer self.control_pool.delete() catch {};

            try self.tx_pool.new(attr_bits);
            errdefer self.tx_pool.delete() catch {};

            try self.qos_pool.new(attr_bits);
            errdefer self.qos_pool.delete() catch {};

            try self.rx_pool.new(attr_bits);
        }

        /// Delete all static memory pools.
        pub fn deinit(self: *@This()) rtx.osError!void {
            try self.rx_pool.delete();
            try self.qos_pool.delete();
            try self.tx_pool.delete();
            try self.control_pool.delete();
        }

        // -----------------------------------------------------------------
        // 1. Control Packet Pool Operations
        // -----------------------------------------------------------------

        pub fn allocControlPacket(self: *const @This(), timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            return (try self.control_pool.alloc(timeout)) orelse mqtt_error.enqueue_failed;
        }

        pub fn freeControlPacket(self: *const @This(), pkt: *ControlPacketType) rtx.osError!void {
            return self.control_pool.free(pkt);
        }

        pub fn createPing(self: *const @This(), timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try serialize.ping(&pkt.buf);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createDisconnect(self: *const @This(), timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try serialize.disconnect(&pkt.buf);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createPuback(self: *const @This(), packetId: u16, timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try serialize.puback(&pkt.buf, packetId);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createPubrec(self: *const @This(), packetId: u16, timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try serialize.pubrec(&pkt.buf, packetId);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createPubrel(self: *const @This(), packetId: u16, dup: bool, timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try serialize.pubrel(&pkt.buf, packetId, dup);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createPubcomp(self: *const @This(), packetId: u16, timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try serialize.pubcomp(&pkt.buf, packetId);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        // -----------------------------------------------------------------
        // 2. Outbound TX Packet Pool Operations
        // -----------------------------------------------------------------

        pub fn allocTxPacket(self: *const @This(), timeout: ?u32) (rtx.osError || mqtt_error)!*TxPacketType {
            return (try self.tx_pool.alloc(timeout)) orelse mqtt_error.enqueue_failed;
        }

        pub fn freeTxPacket(self: *const @This(), pkt: *TxPacketType) rtx.osError!void {
            return self.tx_pool.free(pkt);
        }

        pub fn createConnect(
            self: *const @This(),
            clientID: []const u8,
            username: ?[]const u8,
            password: ?[]const u8,
            timeout: ?u32,
        ) (rtx.osError || mqtt_error)!*TxPacketType {
            const pkt = try self.allocTxPacket(timeout);
            errdefer self.freeTxPacket(pkt) catch {};

            const res = try serialize.connect(&pkt.buf, clientID, username, password);
            pkt.len = res.packetBuffer.len;
            pkt.packetId = res.packetId;
            pkt.qos = .qos0;
            return pkt;
        }

        pub fn createSubscribe(
            self: *const @This(),
            packetId: u16,
            topicFilter: []MQTTString,
            qos: []QoS,
            timeout: ?u32,
        ) (rtx.osError || mqtt_error)!*TxPacketType {
            const pkt = try self.allocTxPacket(timeout);
            errdefer self.freeTxPacket(pkt) catch {};

            const used = try serialize.subscribe(&pkt.buf, packetId, topicFilter, qos);
            pkt.len = used.len;
            pkt.packetId = packetId;
            pkt.qos = .qos1;
            return pkt;
        }

        pub fn createPublish(
            self: *const @This(),
            topic: []const u8,
            payload: []const u8,
            qos: QoS,
            dup: bool,
            packetId: u16,
            timeout: ?u32,
        ) (rtx.osError || mqtt_error)!*TxPacketType {
            const pkt = try self.allocTxPacket(timeout);
            errdefer self.freeTxPacket(pkt) catch {};

            const used = try serialize.publish(&pkt.buf, topic, payload, qos, dup, packetId);
            pkt.len = used.len;
            pkt.packetId = if (qos == .qos0) null else packetId;
            pkt.qos = qos;
            return pkt;
        }

        // -----------------------------------------------------------------
        // 3. QoS / PUBREL State Pool Operations
        // -----------------------------------------------------------------

        pub fn allocQosSlot(
            self: *const @This(),
            packetId: u16,
            timestamp_ms: u32,
            state: QosSlotState,
            tx_packet: ?*TxPacketType,
            timeout: ?u32,
        ) (rtx.osError || mqtt_error)!*QosSlotType {
            const slot = (try self.qos_pool.alloc(timeout)) orelse return mqtt_error.enqueue_failed;
            slot.* = .{
                .packetId = packetId,
                .timestamp_ms = timestamp_ms,
                .retries = 0,
                .state = state,
                .tx_packet = tx_packet,
            };
            return slot;
        }

        /// Release the retained TX packet buffer (if any) without freeing the QoS slot itself
        /// (e.g. when transitioning an outbound QoS 2 publish from `wait_pubrec` to `wait_pubcomp`).
        pub fn releaseQosTxPacket(self: *const @This(), slot: *QosSlotType) rtx.osError!void {
            if (slot.tx_packet) |pkt| {
                slot.tx_packet = null;
                try self.freeTxPacket(pkt);
            }
        }

        /// Free the QoS slot and any attached TX packet back to their respective pools.
        pub fn freeQosSlot(self: *const @This(), slot: *QosSlotType) rtx.osError!void {
            try self.releaseQosTxPacket(slot);
            try self.qos_pool.free(slot);
        }

        // -----------------------------------------------------------------
        // 4. Inbound RX Publish Pool Operations
        // -----------------------------------------------------------------

        pub fn allocRxPublish(self: *const @This(), timeout: ?u32) (rtx.osError || mqtt_error)!*RxPublishType {
            return (try self.rx_pool.alloc(timeout)) orelse mqtt_error.enqueue_failed;
        }

        /// Deserialize an incoming `PUBLISH` frame in-place inside an allocated `RxPublishType` block.
        pub fn parseRxPublish(_: *const @This(), rx_pkt: *RxPublishType, packet_len: usize) mqtt_error!void {
            if (packet_len > rx_pkt.raw_buf.len) {
                return mqtt_error.packetlen;
            }
            rx_pkt.len = packet_len;
            rx_pkt.response = try deserialize.publish(rx_pkt.slice());
        }

        pub fn freeRxPublish(self: *const @This(), rx_pkt: *RxPublishType) rtx.osError!void {
            return self.rx_pool.free(rx_pkt);
        }
    };
}

/// MQTT Client integrating connection transport and static memory pools.
pub fn MqttClient(
    comptime connectionType: type,
    comptime name: []const u8,
    comptime pool_config: MqttPoolConfig,
) type {
    return struct {
        pub const PoolsType = MqttPools(name, pool_config);
        pub const ControlPacketType = PoolsType.ControlPacketType;
        pub const TxPacketType = PoolsType.TxPacketType;
        pub const QosSlotType = PoolsType.QosSlotType;
        pub const RxPublishType = PoolsType.RxPublishType;

        conn: connectionType = undefined,
        pools: PoolsType = PoolsType.default(),

        pub fn default() @This() {
            return .{
                .conn = undefined,
                .pools = PoolsType.default(),
            };
        }

        pub fn init(self: *@This(), pool_attr_bits: u32) !void {
            try self.pools.init(pool_attr_bits);
            errdefer self.pools.deinit() catch {};

            try self.conn.init();
        }

        pub fn deinit(self: *@This()) !void {
            try self.pools.deinit();
        }
    };
}
