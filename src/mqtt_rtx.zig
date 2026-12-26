// Copyright (c) 2023-2026 Francisco Llobet-Blandino and the "Miso Project".
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
// WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

//! Layer 3 — Reusable CMSIS-RTX MQTT client application.
//!
//! Integrates the pure-Zig Paho MQTT packet wrapper (Layer 2) with CMSIS-RTX
//! primitives (static memory pools, message queues, mutex, keep-alive timer,
//! and worker thread) over a generic `ConnectionType` transport.
//!
//! Intentionally free of board/hardware and MISO2 topic/business dependencies.
const std = @import("std");
const rtx = @import("cmsis_rtx");
const paho = @import("paho_mqtt_embedded_c");

// Re-export Layer 2 protocol types so Layer 4 only depends on Layer 3.
pub const MQTTString = paho.MQTTString;
pub const initMQTTString = paho.initMQTTString;
pub const QoS = paho.QoS;
pub const ConnectOptions = paho.ConnectOptions;
pub const publish_response = paho.publish_response;
pub const mqtt_error = paho.mqtt_error;
pub const msgTypes = paho.msgTypes;

pub const keepAliveInterval_s: u16 = paho.default_keep_alive_s;
pub const keepAliveInterval_ms: u32 = 1000 * @as(u32, keepAliveInterval_s);
pub const default_qos_retry_ms: u32 = 2000;

/// Connection state of the MQTT RTX application.
pub const state = enum(i32) {
    err = -1,
    not_connected = 0,
    connecting,
    connected,
    disconnecting,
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
/// Retained in flight when `in_flight == true` until `PUBACK` or `PUBREC` is received.
pub fn TxPacket(comptime max_tx_size: usize) type {
    return struct {
        buf: [max_tx_size]u8 = undefined,
        len: usize = 0,
        packetId: ?u16 = null,
        qos: QoS = .qos0,
        in_flight: bool = false,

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

/// Static memory pools for an MQTT RTX application instance.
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

            const used = try paho.serialize.ping(&pkt.buf);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createDisconnect(self: *const @This(), timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try paho.serialize.disconnect(&pkt.buf);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createPuback(self: *const @This(), packetId: u16, timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try paho.serialize.puback(&pkt.buf, packetId);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createPubrec(self: *const @This(), packetId: u16, timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try paho.serialize.pubrec(&pkt.buf, packetId);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createPubrel(self: *const @This(), packetId: u16, dup: bool, timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try paho.serialize.pubrel(&pkt.buf, packetId, dup);
            pkt.len = @intCast(used.len);
            return pkt;
        }

        pub fn createPubcomp(self: *const @This(), packetId: u16, timeout: ?u32) (rtx.osError || mqtt_error)!*ControlPacketType {
            const pkt = try self.allocControlPacket(timeout);
            errdefer self.freeControlPacket(pkt) catch {};

            const used = try paho.serialize.pubcomp(&pkt.buf, packetId);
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
            options: ConnectOptions,
            timeout: ?u32,
        ) (rtx.osError || mqtt_error)!*TxPacketType {
            const pkt = try self.allocTxPacket(timeout);
            errdefer self.freeTxPacket(pkt) catch {};

            const res = try paho.serialize.connect(&pkt.buf, options);
            pkt.len = res.packetBuffer.len;
            pkt.packetId = res.packetId;
            pkt.qos = .qos0;
            pkt.in_flight = false;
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

            const used = try paho.serialize.subscribe(&pkt.buf, packetId, topicFilter, qos);
            pkt.len = used.len;
            pkt.packetId = packetId;
            pkt.qos = .qos1;
            pkt.in_flight = false;
            return pkt;
        }

        pub fn createPublish(
            self: *const @This(),
            topic: []const u8,
            payload: []const u8,
            qos: QoS,
            dup: bool,
            retain: bool,
            packetId: u16,
            timeout: ?u32,
        ) (rtx.osError || mqtt_error)!*TxPacketType {
            const pkt = try self.allocTxPacket(timeout);
            errdefer self.freeTxPacket(pkt) catch {};

            const used = try paho.serialize.publish(&pkt.buf, topic, payload, qos, dup, retain, packetId);
            pkt.len = used.len;
            pkt.packetId = if (qos == .qos0) null else packetId;
            pkt.qos = qos;
            pkt.in_flight = false;
            return pkt;
        }

        // -----------------------------------------------------------------
        // 3. QoS / PUBREL State Pool Operations
        // -----------------------------------------------------------------

        pub fn allocQosSlot(
            self: *const @This(),
            packetId: u16,
            timestamp_ms: u32,
            slot_state: QosSlotState,
            tx_packet: ?*TxPacketType,
            timeout: ?u32,
        ) (rtx.osError || mqtt_error)!*QosSlotType {
            const slot = (try self.qos_pool.alloc(timeout)) orelse return mqtt_error.enqueue_failed;
            slot.* = .{
                .packetId = packetId,
                .timestamp_ms = timestamp_ms,
                .retries = 0,
                .state = slot_state,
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
            rx_pkt.response = try paho.deserialize.publish(rx_pkt.slice());
        }

        pub fn freeRxPublish(self: *const @This(), rx_pkt: *RxPublishType) rtx.osError!void {
            return self.rx_pool.free(rx_pkt);
        }
    };
}

/// Typed subscribe callback signature invoked when an inbound `PUBLISH` packet is received.
pub fn SubscribeCallbackFn(comptime ContextType: type) type {
    return *const fn (ctx: *ContextType, response: publish_response) void;
}

/// Outbound lifecycle events emitted by `MqttRtxApp`.
pub const MqttClientEvent = enum(u32) {
    disconnected,
    connected,
    error_state,
    ping,
};

/// Typed lifecycle event callback signature emitted by `MqttRtxApp`.
pub fn MqttClientEventCallbackFn(comptime ContextType: type) type {
    return *const fn (ctx: *ContextType, event: MqttClientEvent) void;
}

/// Initialization configuration for `MqttRtxApp`.
pub fn MqttInitConfig(comptime ContextType: type) type {
    return struct {
        pool_attr_bits: u32 = 0,
        sub_topics: []MQTTString = &.{},
        sub_qos: []QoS = &.{},
        ctx: *ContextType,
    };
}

/// Generic CMSIS-RTX MQTT client application integrating transport, static memory pools,
/// QoS 1 retransmission, RTOS worker thread, and keep-alive timer.
///
/// Follows the same compile-time typed-callback pattern as `rtx.StaticThread` and `rtx.StaticTimer`:
/// `contextType`, `on_subscribe`, and `on_event` are mandatory comptime parameters so there is no
/// `*anyopaque` type erasure, no runtime callback function pointers, no null-callback checks, and
/// no trampoline casts.
pub fn MqttRtxApp(
    comptime connectionType: type,
    comptime contextType: type,
    comptime name: []const u8,
    comptime pool_config: MqttPoolConfig,
    comptime on_subscribe: SubscribeCallbackFn(contextType),
    comptime on_event: MqttClientEventCallbackFn(contextType),
) type {
    return struct {
        const Self = @This();

        pub const ContextType = contextType;
        pub const InitConfig = MqttInitConfig(contextType);

        pub const PoolsType = MqttPools(name, pool_config);
        pub const ControlPacketType = PoolsType.ControlPacketType;
        pub const TxPacketType = PoolsType.TxPacketType;
        pub const QosSlotType = PoolsType.QosSlotType;
        pub const RxPublishType = PoolsType.RxPublishType;
        pub const ReaderType = paho.PacketReader(connectionType);

        /// Pointer-sized descriptor sent through the TX StaticMessageQueue.
        pub const TxQueueItem = union(enum) {
            control: *ControlPacketType,
            tx: *TxPacketType,
        };

        pub const tx_queue_depth: usize = pool_config.control_pool_count + pool_config.tx_pool_count;
        pub const default_stack_size: usize = 8192;

        pub const TxQueueType = rtx.StaticMessageQueue(TxQueueItem, tx_queue_depth, name ++ "_txq");
        pub const PingQueueType = rtx.StaticMessageQueue(u32, 1, name ++ "_pingq");
        pub const QosMutexType = rtx.StaticMutex(name ++ "_qosmtx");
        pub const PingTimerType = rtx.StaticTimer(Self, name ++ "_ping_tmr", onPingTimer);
        pub const ThreadType = rtx.StaticThread(Self, default_stack_size, name ++ "_task", taskRunner);

        conn: connectionType = undefined,
        reader: ReaderType = .{},
        pools: PoolsType = PoolsType.default(),

        txQueue: TxQueueType = TxQueueType.default(),
        pingQueue: PingQueueType = PingQueueType.default(),
        qosMutex: QosMutexType = undefined,
        qosSlots: [pool_config.qos_pool_count]?*QosSlotType = .{null} ** pool_config.qos_pool_count,

        pingTimer: PingTimerType = undefined,
        thread: ThreadType = ThreadType.default(),

        packetIdState: u16 = 1,
        state: state = .not_connected,

        connectionCounter: usize = 0,
        disconnectionCounter: usize = 0,
        pingCounter: usize = 0,

        uri: std.Uri = undefined,
        client_id: []const u8 = "miso2",
        username: ?[]const u8 = null,
        password: ?[]const u8 = null,
        sub_topics: []MQTTString = &.{},
        sub_qos: []QoS = &.{},

        /// Typed user context pointer passed to `on_subscribe` and `on_event` (set by `init`).
        ctx: *contextType = undefined,

        initialized: bool = false,
        started: bool = false,

        pub fn default() Self {
            return .{
                .conn = undefined,
                .reader = .{},
                .pools = PoolsType.default(),
                .txQueue = TxQueueType.default(),
                .pingQueue = PingQueueType.default(),
                .qosMutex = undefined,
                .qosSlots = .{null} ** pool_config.qos_pool_count,
                .pingTimer = undefined,
                .thread = ThreadType.default(),
                .packetIdState = 1,
                .state = .not_connected,
                .connectionCounter = 0,
                .disconnectionCounter = 0,
                .pingCounter = 0,
                .uri = undefined,
                .client_id = "miso2",
                .username = null,
                .password = null,
                .sub_topics = &.{},
                .sub_qos = &.{},
                .ctx = undefined,
                .initialized = false,
                .started = false,
            };
        }

        /// Configure the topic filter and QoS slices subscribed upon `connect`.
        pub fn setSubscriptions(
            self: *Self,
            topics: []MQTTString,
            qos: []QoS,
        ) void {
            self.sub_topics = topics;
            self.sub_qos = qos;
        }

        /// Initialize pools, queues, mutex, timer, connection, subscriptions,
        /// and typed callback context (does not start the thread yet).
        pub fn init(self: *Self, config: InitConfig) rtx.osError!void {
            if (self.initialized) return;

            self.qosSlots = .{null} ** pool_config.qos_pool_count;
            self.connectionCounter = 0;
            self.disconnectionCounter = 0;
            self.pingCounter = 0;
            self.state = .not_connected;
            self.packetIdState = 1;

            try self.pools.init(config.pool_attr_bits);
            errdefer self.pools.deinit() catch {};

            try self.txQueue.new(0);
            errdefer self.txQueue.delete() catch {};

            try self.pingQueue.new(0);
            errdefer self.pingQueue.delete() catch {};

            try self.qosMutex.new(rtx.mutex.osMutexPrioInherit);
            errdefer self.qosMutex.delete() catch {};

            try self.pingTimer.new(.osTimerPeriodic, self, 0);
            errdefer self.pingTimer.delete() catch {};

            self.conn.init() catch return rtx.osError.osError;
            self.reader.bind(&self.conn);

            self.setSubscriptions(config.sub_topics, config.sub_qos);
            self.ctx = config.ctx;

            self.initialized = true;
        }

        /// Start the MQTT client RTOS thread (only starts once).
        /// Requires `init()` to have been called beforehand.
        pub fn start(
            self: *Self,
            uri: *const std.Uri,
            client_id: []const u8,
            priority: rtx.thread.osThreadPriority,
        ) rtx.osError!void {
            if (self.started) return;
            if (!self.initialized) return rtx.osError.osErrorResource;
            self.uri = uri.*;
            self.client_id = client_id;
            try self.thread.new(self, 0, priority);
            self.started = true;
        }

        pub fn deinit(self: *Self) !void {
            self.cleanupInFlight();
            try self.pingTimer.delete();
            try self.qosMutex.delete();
            try self.pingQueue.delete();
            try self.txQueue.delete();
            try self.pools.deinit();
        }

        /// XorShift 16-bit non-zero Packet ID generator.
        fn generatePacketId(self: *Self) u16 {
            if (self.packetIdState != 0) {
                self.packetIdState ^= self.packetIdState << 7;
                self.packetIdState ^= self.packetIdState >> 9;
                self.packetIdState ^= self.packetIdState << 8;
            } else {
                self.packetIdState = 1;
            }
            return self.packetIdState;
        }

        /// Callback invoked when a subscribed `PUBLISH` packet arrives from the broker.
        pub fn process_subscribe(self: *Self, response: publish_response) void {
            on_subscribe(self.ctx, response);
        }

        /// Notify the registered lifecycle event callback (called from `mqtt_task`).
        inline fn notifyEvent(self: *Self, event: MqttClientEvent) void {
            on_event(self.ctx, event);
        }

        /// Serialize and enqueue an outbound `PUBLISH` message using the static TX and QoS pools.
        pub fn publish(
            self: *Self,
            topic: []const u8,
            payload: []const u8,
            qos: QoS,
        ) !void {
            const id: u16 = if (qos == .qos0) 0 else self.generatePacketId();
            const pkt = try self.pools.createPublish(topic, payload, qos, false, false, id, 0);
            var pkt_owned_by_slot = false;
            errdefer if (!pkt_owned_by_slot) {
                self.pools.freeTxPacket(pkt) catch {};
            };

            if (qos == .qos1) {
                const deadline = rtx.kernel.getTickCount() +% default_qos_retry_ms;
                pkt.in_flight = true;
                const slot = try self.pools.allocQosSlot(id, deadline, .wait_puback, pkt, 0);
                pkt_owned_by_slot = true;
                errdefer self.pools.freeQosSlot(slot) catch {};

                try self.insertQosSlot(slot);
                errdefer _ = self.removeAndFreeQosSlot(id, .wait_puback);

                try self.txQueue.put(&.{ .tx = pkt }, 0, 0);
            } else {
                pkt.in_flight = false;
                try self.txQueue.put(&.{ .tx = pkt }, 0, 0);
            }
        }

        fn insertQosSlot(self: *Self, slot: *QosSlotType) !void {
            try self.qosMutex.acquire(rtx.osWaitForever);
            defer self.qosMutex.release() catch {};

            for (&self.qosSlots) |*entry| {
                if (entry.* == null) {
                    entry.* = slot;
                    return;
                }
            }
            return mqtt_error.enqueue_failed;
        }

        fn removeAndFreeQosSlot(self: *Self, packetId: u16, expected_state: QosSlotState) bool {
            self.qosMutex.acquire(rtx.osWaitForever) catch return false;
            defer self.qosMutex.release() catch {};

            for (&self.qosSlots) |*entry| {
                if (entry.*) |slot| {
                    if (slot.packetId == packetId and slot.state == expected_state) {
                        entry.* = null;
                        self.pools.freeQosSlot(slot) catch {};
                        return true;
                    }
                }
            }
            return false;
        }

        /// Check for expired QoS 1 packets and re-enqueue them with the MQTT `DUP` bit set.
        fn pruneAndRetryQos1(self: *Self) !void {
            const now = rtx.kernel.getTickCount();

            try self.qosMutex.acquire(rtx.osWaitForever);
            defer self.qosMutex.release() catch {};

            for (&self.qosSlots) |*entry| {
                if (entry.*) |slot| {
                    if (slot.state == .wait_puback and @as(i32, @bitCast(now -% slot.timestamp_ms)) >= 0) {
                        if (slot.tx_packet) |pkt| {
                            // Set DUP bit (bit 3 of fixed header byte 0) in-place
                            pkt.buf[0] |= (1 << 3);
                            slot.retries +|= 1;
                            slot.timestamp_ms = now +% default_qos_retry_ms;
                            try self.txQueue.put(&.{ .tx = pkt }, 0, 0);
                        }
                    }
                }
            }
        }

        /// Drain and transmit all pending packets in `txQueue`.
        pub fn processSendQueue(self: *Self) !void {
            while (try self.txQueue.getMsg(0)) |item| {
                switch (item.msg) {
                    .control => |ctrl_pkt| {
                        defer self.pools.freeControlPacket(ctrl_pkt) catch {};
                        _ = try self.conn.send(ctrl_pkt.slice());
                    },
                    .tx => |tx_pkt| {
                        const free_immediately = !tx_pkt.in_flight;
                        errdefer if (free_immediately) {
                            self.pools.freeTxPacket(tx_pkt) catch {};
                        };

                        _ = try self.conn.send(tx_pkt.slice());

                        if (free_immediately) {
                            try self.pools.freeTxPacket(tx_pkt);
                        }
                    },
                }
            }
        }

        /// Release all queued and in-flight pool blocks on disconnect.
        fn cleanupInFlight(self: *Self) void {
            while (self.txQueue.getMsg(0) catch null) |item| {
                switch (item.msg) {
                    .control => |ctrl_pkt| self.pools.freeControlPacket(ctrl_pkt) catch {},
                    .tx => |tx_pkt| {
                        if (!tx_pkt.in_flight) {
                            self.pools.freeTxPacket(tx_pkt) catch {};
                        }
                    },
                }
            }

            if (self.qosMutex.acquire(rtx.osWaitForever)) |_| {
                defer self.qosMutex.release() catch {};
                for (&self.qosSlots) |*entry| {
                    if (entry.*) |slot| {
                        entry.* = null;
                        self.pools.freeQosSlot(slot) catch {};
                    }
                }
            } else |_| {}

            self.pingQueue.reset() catch {};
        }

        fn onPingTimer(self: *Self) void {
            const curr_tick = rtx.kernel.getTickCount();
            self.pingQueue.put(&curr_tick, 0, 0) catch return;
            self.pingCounter +|= 1;

            const ping_pkt = self.pools.createPing(0) catch return;
            self.txQueue.put(&.{ .control = ping_pkt }, 0, 0) catch {
                self.pools.freeControlPacket(ping_pkt) catch {};
            };
        }

        /// Connect to the MQTT broker and subscribe to configured topics.
        pub fn connect(self: *Self, uri: *const std.Uri) !void {
            self.state = .connecting;
            self.connectionCounter +|= 1;
            errdefer {
                self.state = .err;
                self.conn.close() catch {};
            }

            try self.conn.init();
            try self.conn.open(uri, null);
            self.reader.bind(&self.conn);

            const conn_pkt = try self.pools.createConnect(
                .{
                    .client_id = self.client_id,
                    .username = self.username,
                    .password = self.password,
                    .keep_alive_s = keepAliveInterval_s,
                },
                0,
            );
            self.txQueue.put(&.{ .tx = conn_pkt }, 0, 0) catch |err| {
                self.pools.freeTxPacket(conn_pkt) catch {};
                return err;
            };

            try self.processSendQueue();

            // Wait for CONNACK
            if (try self.conn.waitRx(5)) {
                const rx_pkt = try self.pools.allocRxPublish(0);
                defer self.pools.freeRxPublish(rx_pkt) catch {};

                const read_ret = self.reader.read(&rx_pkt.raw_buf);
                if (read_ret.msg_type == .connack) {
                    try paho.deserialize.connack(rx_pkt.raw_buf[0..read_ret.len]);
                } else {
                    return mqtt_error.connect_failed;
                }
            } else {
                return mqtt_error.connect_failed;
            }

            // Subscribe if subscription topics are configured
            if (self.sub_topics.len > 0 and self.sub_topics.len == self.sub_qos.len) {
                const packetId = self.generatePacketId();
                const sub_pkt = try self.pools.createSubscribe(
                    packetId,
                    self.sub_topics,
                    self.sub_qos,
                    0,
                );
                self.txQueue.put(&.{ .tx = sub_pkt }, 0, 0) catch |err| {
                    self.pools.freeTxPacket(sub_pkt) catch {};
                    return err;
                };

                try self.processSendQueue();

                if (try self.conn.waitRx(5)) {
                    const rx_pkt = try self.pools.allocRxPublish(0);
                    defer self.pools.freeRxPublish(rx_pkt) catch {};

                    const read_ret = self.reader.read(&rx_pkt.raw_buf);
                    if (read_ret.msg_type == .suback) {
                        var granted_qos: [8]QoS = .{.qos0} ** 8;
                        const max_subs = @min(granted_qos.len, self.sub_qos.len);
                        const res = try paho.deserialize.suback(
                            rx_pkt.raw_buf[0..read_ret.len],
                            granted_qos[0..max_subs],
                        );
                        if (res.packetId != packetId) {
                            return mqtt_error.parse_failed;
                        }
                    } else {
                        return mqtt_error.connect_failed;
                    }
                } else {
                    return mqtt_error.connect_failed;
                }
            }

            self.state = .connected;
            try self.pingTimer.start(keepAliveInterval_ms);
            self.notifyEvent(.connected);
        }

        /// Disconnect cleanly from the MQTT broker.
        pub fn disconnect(self: *Self) !void {
            self.state = .disconnecting;
            self.pingTimer.stop() catch {};
            defer {
                self.conn.close() catch {};
                self.cleanupInFlight();
                self.state = .not_connected;
                self.disconnectionCounter +|= 1;
                self.notifyEvent(.disconnected);
            }

            const disc_pkt = try self.pools.createDisconnect(0);
            self.txQueue.put(&.{ .control = disc_pkt }, 0, 0) catch |err| {
                self.pools.freeControlPacket(disc_pkt) catch {};
                return err;
            };
            try self.processSendQueue();
        }

        /// Run a single connected session loop until disconnected or error.
        pub fn loop(self: *Self, uri: *const std.Uri) !void {
            try self.connect(uri);
            defer self.disconnect() catch {};

            session: while (true) {
                try self.pruneAndRetryQos1();
                try self.processSendQueue();

                while (self.conn.waitRx(1) catch false) {
                    const rx_pkt = try self.pools.allocRxPublish(0);
                    defer self.pools.freeRxPublish(rx_pkt) catch {};

                    const read_ret = self.reader.read(&rx_pkt.raw_buf);
                    switch (read_ret.msg_type) {
                        .try_again => {},
                        .publish => {
                            try self.pools.parseRxPublish(rx_pkt, read_ret.len);

                            if (rx_pkt.response.qos == .qos1) {
                                const ack_pkt = try self.pools.createPuback(rx_pkt.response.packetId, 0);
                                self.txQueue.put(&.{ .control = ack_pkt }, 0, 0) catch |err| {
                                    self.pools.freeControlPacket(ack_pkt) catch {};
                                    return err;
                                };
                                try self.processSendQueue();
                            }

                            if (rx_pkt.response.qos != .qos2) {
                                self.process_subscribe(rx_pkt.response);
                            }
                        },
                        .puback => {
                            const resp = try paho.deserialize.puback(rx_pkt.raw_buf[0..read_ret.len]);
                            if (!self.removeAndFreeQosSlot(resp.packetId, .wait_puback)) {
                                return mqtt_error.qos_packet_not_found;
                            }
                        },
                        .pingresp => {
                            _ = self.pingQueue.getMsg(0) catch null;
                            self.notifyEvent(.ping);
                        },
                        .connack => {
                            try paho.deserialize.connack(rx_pkt.raw_buf[0..read_ret.len]);
                        },
                        .suback => {
                            var granted_qos: [8]QoS = .{.qos0} ** 8;
                            _ = try paho.deserialize.suback(rx_pkt.raw_buf[0..read_ret.len], &granted_qos);
                        },
                        .unsuback, .pubrec, .pubrel, .pubcomp => {},
                        .connect, .subscribe, .disconnect, .unsubscribe, .pingreq, .err_msg => break :session,
                    }
                }
            }
        }

        fn taskRunner(self: ?*Self) void {
            const client = self orelse return;
            while (true) {
                client.loop(&client.uri) catch {
                    client.state = .err;
                    client.cleanupInFlight();
                    client.notifyEvent(.error_state);
                    rtx.osDelay(1000) catch {};
                };
            }
        }
    };
}

/// Alias kept for readability when referring to the RTX MQTT client type.
pub const MqttClient = MqttRtxApp;
