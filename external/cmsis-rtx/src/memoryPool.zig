// Copyright 2026 Francisco Llobet-Blandino
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//    http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
const core = @import("core.zig");
const c = core.c;

pub const osError = core.osError;
const osErrorMap = core.osErrorMap;

pub const osMemoryPoolAttr_t = c.osMemoryPoolAttr_t;
pub const osMemoryPoolId_t = c.osMemoryPoolId_t;
pub const osRtxMemoryPool_t = c.osRtxMemoryPool_t;

fn memoryPoolMemSize(comptime block_count: usize, comptime block_size: usize) usize {
    return @intCast(4 * @as(u32, @intCast(block_count)) * ((@as(u32, @intCast(block_size)) + 3) / 4));
}

pub fn MemoryPool(comptime T: type) type {
    comptime {
        if (@sizeOf(T) == 0) {
            @compileError("MemoryPool block type T must have a non-zero size");
        }
    }

    return struct {
        id: osMemoryPoolId_t = undefined,

        pub fn default() @This() {
            return .{ .id = undefined };
        }

        pub fn create(id: osMemoryPoolId_t) @This() {
            return .{ .id = id };
        }

        pub fn new(self: *@This(), block_count: u32, attr: ?*const osMemoryPoolAttr_t) osError!void {
            self.id = c.osMemoryPoolNew(block_count, @sizeOf(T), attr);
            if (self.id == null) return osError.osErrorResource;
        }

        pub fn getName(self: *const @This()) ?[*:0]const u8 {
            return c.osMemoryPoolGetName(self.id);
        }

        pub fn alloc(self: *const @This(), timeout: ?u32) osError!?*T {
            const ptr = c.osMemoryPoolAlloc(self.id, timeout orelse core.osWaitForever);
            return if (ptr == null) null else @ptrCast(@alignCast(ptr));
        }

        pub fn free(self: *const @This(), block: *T) osError!void {
            return osErrorMap(c.osMemoryPoolFree(self.id, @ptrCast(block)));
        }

        pub fn getCapacity(self: *const @This()) u32 {
            return c.osMemoryPoolGetCapacity(self.id);
        }

        pub fn getBlockSize(self: *const @This()) u32 {
            return c.osMemoryPoolGetBlockSize(self.id);
        }

        pub fn getCount(self: *const @This()) u32 {
            return c.osMemoryPoolGetCount(self.id);
        }

        pub fn getSpace(self: *const @This()) u32 {
            return c.osMemoryPoolGetSpace(self.id);
        }

        pub fn delete(self: *const @This()) osError!void {
            return osErrorMap(c.osMemoryPoolDelete(self.id));
        }
    };
}

/// Static memory pool with compile-time control block and storage allocation.
pub fn StaticMemoryPool(
    comptime T: type,
    comptime block_count: usize,
    comptime name: [*:0]const u8,
) type {
    comptime {
        if (@sizeOf(T) == 0) {
            @compileError("StaticMemoryPool block type T must have a non-zero size");
        }
        if (block_count == 0) {
            @compileError("StaticMemoryPool block_count must be greater than zero");
        }
    }

    return struct {
        /// Memory pool object.
        mp: MemoryPool(T) = undefined,

        /// Control block, 32-bit alignment needed.
        cb: osRtxMemoryPool_t align(4) = undefined,

        /// Storage memory, aligned to at least 32-bit or @alignOf(T).
        storage: [memoryPoolMemSize(block_count, @sizeOf(T))]u8 align(@max(4, @alignOf(T))) = undefined,

        pub fn default() @This() {
            return .{
                .mp = MemoryPool(T).default(),
                .cb = undefined,
                .storage = undefined,
            };
        }

        /// Create a new static memory pool.
        pub fn new(self: *@This(), attr_bits: u32) osError!void {
            const attr: c.osMemoryPoolAttr_t = .{
                .name = name,
                .attr_bits = attr_bits,
                .cb_mem = &self.cb,
                .cb_size = @sizeOf(osRtxMemoryPool_t),
                .mp_mem = self.storage[0..].ptr,
                .mp_size = self.storage.len,
            };

            try self.mp.new(block_count, &attr);
        }

        /// Get memory pool reference.
        pub fn getMemoryPoolRef(self: *const @This()) *const MemoryPool(T) {
            return &self.mp;
        }

        /// Get memory pool name.
        pub fn getName(self: *const @This()) ?[*:0]const u8 {
            return self.mp.getName();
        }

        /// Allocate a block from the pool.
        pub fn alloc(self: *const @This(), timeout: ?u32) osError!?*T {
            return self.mp.alloc(timeout);
        }

        /// Return a block to the pool.
        pub fn free(self: *const @This(), block: *T) osError!void {
            return self.mp.free(block);
        }

        /// Get maximum number of memory blocks.
        pub fn getCapacity(self: *const @This()) u32 {
            return self.mp.getCapacity();
        }

        /// Get the block size in bytes.
        pub fn getBlockSize(self: *const @This()) u32 {
            return self.mp.getBlockSize();
        }

        /// Get number of blocks currently used.
        pub fn getCount(self: *const @This()) u32 {
            return self.mp.getCount();
        }

        /// Get number of blocks available.
        pub fn getSpace(self: *const @This()) u32 {
            return self.mp.getSpace();
        }

        /// Delete the memory pool.
        pub fn delete(self: *const @This()) osError!void {
            return self.mp.delete();
        }
    };
}
