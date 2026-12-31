/*
 * Copyright (c) 2023-2026 Francisco Llobet-Blandino and the "Miso Project".
 * SPDX-License-Identifier: MIT
 *
 * Thin C wrapper around NXP MCUXpresso FTFx (FTFC) flash & LMEM cache drivers
 * split per hardware section (PFlash, DFlash, FlexRAM, Emulated EEPROM) so Zig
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

typedef struct
{
    uint32_t base;
    uint32_t total_size;
    bool available;
} board_flexram_region_info_t;

typedef struct
{
    board_flash_region_info_t pflash;
    board_flash_region_info_t dflash;
    board_flexram_region_info_t flexram;
    board_flexram_region_info_t eeprom;
} board_ftfc_info_t;

typedef enum
{
    BOARD_FLEXRAM_MODE_UNKNOWN = 0,
    BOARD_FLEXRAM_MODE_RAM     = 1,
    BOARD_FLEXRAM_MODE_EEPROM  = 2,
} board_flexram_mode_t;

typedef struct
{
    uint8_t brownout_status;
    uint16_t records_require_maintenance;
    uint16_t sector_erase_count;
} board_eeprom_qw_status_t;

/* Controller initialization */
int32_t board_ftfc_init(board_ftfc_info_t *info);

/* Program Flash (PFlash) */
int32_t board_pflash_erase(uint32_t addr, uint32_t len_bytes);
int32_t board_pflash_program(uint32_t addr, const uint8_t *src, uint32_t len_bytes);
int32_t board_pflash_program_section(uint32_t addr, const uint8_t *src, uint32_t len_bytes);
int32_t board_pflash_verify_erase(uint32_t addr, uint32_t len_bytes);
int32_t board_pflash_verify_program(uint32_t addr,
                                    const uint8_t *expected,
                                    uint32_t len_bytes,
                                    uint32_t *fail_addr,
                                    uint32_t *fail_data);
int32_t board_pflash_get_protection(uint32_t *prot_mask);
int32_t board_pflash_set_protection(uint32_t prot_mask);

/* Data Flash (FlexNVM DFlash) */
int32_t board_dflash_erase(uint32_t addr, uint32_t len_bytes);
int32_t board_dflash_program(uint32_t addr, const uint8_t *src, uint32_t len_bytes);
int32_t board_dflash_program_section(uint32_t addr, const uint8_t *src, uint32_t len_bytes);
int32_t board_dflash_verify_erase(uint32_t addr, uint32_t len_bytes);
int32_t board_dflash_verify_program(uint32_t addr,
                                    const uint8_t *expected,
                                    uint32_t len_bytes,
                                    uint32_t *fail_addr,
                                    uint32_t *fail_data);
int32_t board_dflash_get_protection(uint8_t *prot_mask);
int32_t board_dflash_set_protection(uint8_t prot_mask);

/* FlexRAM (Traditional RAM mode) */
board_flexram_mode_t board_flexram_get_mode(void);
int32_t board_flexram_set_ram_mode(void);
int32_t board_flexram_write(uint32_t addr, const uint8_t *src, uint32_t len_bytes);

/* Emulated EEPROM (FlexRAM backed by FlexNVM) */
int32_t board_eeprom_set_eeprom_mode(void);
int32_t board_eeprom_partition(bool load_on_reset, uint8_t eeesize_code, uint8_t depart_code);
int32_t board_eeprom_write(uint32_t addr, const uint8_t *src, uint32_t len_bytes);
int32_t board_eeprom_qw_enable(uint16_t qw_size_bytes);
int32_t board_eeprom_qw_status(board_eeprom_qw_status_t *out_status);
int32_t board_eeprom_qw_recover(void);
int32_t board_eeprom_get_protection(uint8_t *prot_mask);
int32_t board_eeprom_set_protection(uint8_t prot_mask);

#ifdef __cplusplus
}
#endif

#endif /* BOARD_FLASH_SHIM_H_ */
