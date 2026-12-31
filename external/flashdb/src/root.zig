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

//! First-level Zig facade over Armink's FlashDB (`external/flashdb/FlashDB`).
//!
//! Structured after `external/cmsis-rtx`, `external/paho.mqtt.embedded-c`, and
//! `fatfs.zig`: RTOS-agnostic, allocation-free, error-mapped wrappers over the
//! FlashDB KVDB, TSDB, Blob, and FAL C APIs.

pub const core = @import("core.zig");
pub const c = core.c;
pub const kvdb = @import("kvdb.zig");
pub const tsdb = @import("tsdb.zig");
pub const fal = @import("fal.zig");

// Core re-exports
pub const fdbError = core.fdbError;
pub const Error = core.Error;
pub const fdbErrorMap = core.fdbErrorMap;
pub const mapErr = core.mapErr;
pub const Blob = core.Blob;
pub const DbType = core.DbType;
pub const SectorStoreStatus = core.SectorStoreStatus;
pub const SectorDirtyStatus = core.SectorDirtyStatus;
pub const LockFn = core.LockFn;
pub const UnlockFn = core.UnlockFn;
pub const calcCrc32 = core.calcCrc32;
pub const sw_version = core.sw_version;
pub const sw_version_num = core.sw_version_num;
pub const write_gran_bits = core.write_gran_bits;
pub const kv_name_max = core.kv_name_max;

// KVDB re-exports
pub const Kvdb = kvdb.Kvdb;
pub const Kv = kvdb.Kv;
pub const KvIterator = kvdb.KvIterator;
pub const KvStatus = kvdb.KvStatus;
pub const DefaultKvNode = kvdb.DefaultKvNode;
pub const DefaultKv = kvdb.DefaultKv;

// TSDB re-exports
pub const Tsdb = tsdb.Tsdb;
pub const Tsl = tsdb.Tsl;
pub const TslStatus = tsdb.TslStatus;
pub const TslCallback = tsdb.TslCallback;
pub const Time = tsdb.Time;
pub const GetTimeFn = tsdb.GetTimeFn;

// FAL re-exports
pub const falError = fal.falError;
pub const FalFlashDev = fal.FlashDev;
pub const FalPartition = fal.Partition;
