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

//! Layer 4 — Concrete MISO2 MQTT service / application instance.
//!
//! Composes `mqtt_rtx.MqttRtxApp` (Layer 3) with MISO2's TCP transport,
//! static pool sizing, device topics, and application-level handlers.
const std = @import("std");
const board = @import("board");
const rtx = @import("cmsis_rtx");
const mqtt_rtx = @import("mqtt_rtx.zig");
const connection = @import("connection.zig");
const simpleConnection = @import("simpleConnection.zig");

pub const QoS = mqtt_rtx.QoS;
pub const publish_response = mqtt_rtx.publish_response;
pub const mqtt_error = mqtt_rtx.mqtt_error;
pub const MqttPoolConfig = mqtt_rtx.MqttPoolConfig;
pub const MqttPools = mqtt_rtx.MqttPools;
pub const MqttRtxApp = mqtt_rtx.MqttRtxApp;
pub const MqttClient = mqtt_rtx.MqttClient;
pub const MqttClientEvent = mqtt_rtx.MqttClientEvent;
pub const MqttClientEventCallbackFn = mqtt_rtx.MqttClientEventCallbackFn;

pub const fw_update_topic = "zig/fw";
pub const conf_update_topic = "zig/conf";
pub const reset_topic = "zig/reset";

pub const default_pool_config = MqttPoolConfig{
    .control_pool_count = 8,
    .tx_packet_size = 256,
    .tx_pool_count = 4,
    .qos_pool_count = 4,
    .rx_packet_size = 512,
    .rx_pool_count = 2,
};

pub const TcpConnectionType = connection.Connection(
    simpleConnection.LwipConnection(.tcp_ip4),
);

/// Concrete MISO2 MQTT Service wrapping `MqttRtxApp` over `TcpConnectionType`.
pub const MqttService = struct {
    const Self = @This();

    pub const RtxAppType = MqttRtxApp(
        TcpConnectionType,
        "mqtt",
        default_pool_config,
    );

    rtx_app: RtxAppType = RtxAppType.default(),

    sub_topics: [2]mqtt_rtx.MQTTString = .{
        mqtt_rtx.initMQTTString(fw_update_topic),
        mqtt_rtx.initMQTTString(conf_update_topic),
    },
    sub_qos: [2]QoS = .{
        .qos1,
        .qos1,
    },

    on_event: ?MqttClientEventCallbackFn = null,
    on_event_ctx: ?*anyopaque = null,

    pub fn default() Self {
        return .{
            .rtx_app = RtxAppType.default(),
            .sub_topics = .{
                mqtt_rtx.initMQTTString(fw_update_topic),
                mqtt_rtx.initMQTTString(conf_update_topic),
            },
            .sub_qos = .{
                .qos1,
                .qos1,
            },
            .on_event = null,
            .on_event_ctx = null,
        };
    }

    /// Initialize the underlying MQTT RTX application, subscriptions, and callbacks.
    pub fn init(self: *Self) !void {
        try self.rtx_app.init(0);
        self.rtx_app.setSubscriptions(&self.sub_topics, &self.sub_qos);
        self.rtx_app.setSubscribeCallback(onSubscribeTrampoline, @ptrCast(self));
        self.rtx_app.setEventCallback(onEventTrampoline, @ptrCast(self));
    }

    /// Register an application-level callback for MQTT lifecycle events.
    pub fn setEventCallback(
        self: *Self,
        cb: ?MqttClientEventCallbackFn,
        ctx: ?*anyopaque,
    ) void {
        self.on_event = cb;
        self.on_event_ctx = ctx;
    }

    /// Start the MQTT RTX worker thread and connect to `uri`.
    pub fn start(
        self: *Self,
        uri: *const std.Uri,
        client_id: []const u8,
        priority: rtx.thread.osThreadPriority,
    ) !void {
        if (!self.rtx_app.initialized) {
            try self.init();
        }
        try self.rtx_app.start(uri, client_id, priority);
    }

    /// Publish a message to `topic` with the specified QoS (`.qos0` or `.qos1`).
    pub fn publish(
        self: *Self,
        topic: []const u8,
        payload: []const u8,
        qos: QoS,
    ) !void {
        return self.rtx_app.publish(topic, payload, qos);
    }

    /// Handle an inbound `PUBLISH` message received from the broker.
    pub fn process_subscribe(self: *Self, response: publish_response) void {
        _ = self;
        var buf: [128]u8 = undefined;
        @memset(&buf, 0);

        const msg = std.fmt.bufPrintZ(
            &buf,
            "publish received: {d}, qos={d} topic={s} payload={s}\r\n",
            .{
                response.packetId,
                @intFromEnum(response.qos),
                response.topic,
                response.payload,
            },
        ) catch return;

        _ = board.c.printf("%s", msg.ptr);
    }

    fn onSubscribeTrampoline(ctx: ?*anyopaque, response: publish_response) void {
        const self: *Self = @ptrCast(@alignCast(ctx orelse return));
        self.process_subscribe(response);
    }

    /// Handle MQTT lifecycle events inside `MqttService` and forward to any registered listener.
    pub fn process_event(self: *Self, event: MqttClientEvent) void {
        if (self.on_event) |cb| {
            cb(self.on_event_ctx, event);
        }
    }

    fn onEventTrampoline(ctx: ?*anyopaque, event: MqttClientEvent) void {
        const self: *Self = @ptrCast(@alignCast(ctx orelse return));
        self.process_event(event);
    }

    pub fn deinit(self: *Self) !void {
        try self.rtx_app.deinit();
    }
};

pub var service = MqttService.default();
