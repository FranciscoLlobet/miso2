/*
 * Copyright (c) 2023-2026 Francisco Llobet-Blandino and the "Miso Project".
 * SPDX-License-Identifier: MIT
 *
 * Thin C wrapper around NXP MCUXpresso FTFx flash & LMEM cache drivers so Zig
 * does not have to translate `ftfx_config_t` (which contains anonymous bitfields
 * that translate-c lowers to opaque structs).
 */

#ifndef BOARD_FLASH_SHIM_H_
#define BOARD_FLASH_SHIM_H_

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct
{
    uint32_t base;
    uint32_t total_size;
    uint32_t sector_size;
    bool available;
} board_flash_region_info_t;

int32_t board_flash_init(board_flash_region_info_t *pflash_info,
                         board_flash_region_info_t *dflash_info);

int32_t board_flash_erase(bool is_dflash, uint32_t addr, uint32_t len_bytes);

int32_t board_flash_program(bool is_dflash, uint32_t addr, const uint8_t *src, uint32_t len_bytes);

int32_t board_flash_verify_erase(bool is_dflash, uint32_t addr, uint32_t len_bytes);

int32_t board_flash_verify_program(bool is_dflash,
                                   uint32_t addr,
                                   const uint8_t *expected,
                                   uint32_t len_bytes,
                                   uint32_t *fail_addr,
                                   uint32_t *fail_data);

#ifdef __cplusplus
}
#endif

#endif /* BOARD_FLASH_SHIM_H_ */
