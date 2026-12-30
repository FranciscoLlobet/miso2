/*
 * Copyright (c) 2023-2026 Francisco Llobet-Blandino and the "Miso Project".
 * SPDX-License-Identifier: MIT
 */

#include "flash_shim.h"

#include <string.h>

#include "fsl_cache.h"
#include "fsl_flash.h"

static flash_config_t s_pflash_config;
static flexnvm_config_t s_dflash_config;
static ftfx_cache_config_t s_pflash_cache;
static ftfx_cache_config_t s_dflash_cache;
static bool s_dflash_ready = false;

static inline uint32_t flash_enter_critical(void)
{
    uint32_t primask = __get_PRIMASK();
    __disable_irq();
    return primask;
}

static inline void flash_exit_critical(uint32_t primask)
{
    __DSB();
    __ISB();
    if (primask == 0U)
    {
        __enable_irq();
    }
}

int32_t board_flash_init(board_flash_region_info_t *pflash_info,
                         board_flash_region_info_t *dflash_info)
{
    status_t status;

    memset(&s_pflash_config, 0, sizeof(s_pflash_config));
    memset(&s_dflash_config, 0, sizeof(s_dflash_config));
    memset(&s_pflash_cache, 0, sizeof(s_pflash_cache));
    memset(&s_dflash_cache, 0, sizeof(s_dflash_cache));
    s_dflash_ready = false;

    status = FLASH_Init(&s_pflash_config);
    if (status != kStatus_FTFx_Success)
    {
        return status;
    }

    s_pflash_cache.flashMemoryIndex = 0U;
    status = FTFx_CACHE_Init(&s_pflash_cache);
    if (status != kStatus_FTFx_Success)
    {
        return status;
    }

    if (pflash_info != NULL)
    {
        uint32_t base   = 0U;
        uint32_t total  = 0U;
        uint32_t sector = 0U;
        (void)FLASH_GetProperty(&s_pflash_config, kFLASH_PropertyPflash0BlockBaseAddr, &base);
        (void)FLASH_GetProperty(&s_pflash_config, kFLASH_PropertyPflash0TotalSize, &total);
        (void)FLASH_GetProperty(&s_pflash_config, kFLASH_PropertyPflash0SectorSize, &sector);
        pflash_info->base        = base;
        pflash_info->total_size  = total;
        pflash_info->sector_size = sector;
        pflash_info->available   = (total > 0U);
    }

    if (dflash_info != NULL)
    {
        dflash_info->base        = 0U;
        dflash_info->total_size  = 0U;
        dflash_info->sector_size = 0U;
        dflash_info->available   = false;
    }

#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (FLEXNVM_Init(&s_dflash_config) == kStatus_FTFx_Success)
    {
        s_dflash_cache.flashMemoryIndex = 1U;
        if (FTFx_CACHE_Init(&s_dflash_cache) == kStatus_FTFx_Success)
        {
            uint32_t dbase   = 0U;
            uint32_t dtotal  = 0U;
            uint32_t dsector = 0U;
            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyDflashBlockBaseAddr, &dbase);
            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyDflashTotalSize, &dtotal);
            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyDflashSectorSize, &dsector);
            if ((dtotal > 0U) && (dtotal != 0xFFFFFFFFU))
            {
                s_dflash_ready = true;
                if (dflash_info != NULL)
                {
                    dflash_info->base        = dbase;
                    dflash_info->total_size  = dtotal;
                    dflash_info->sector_size = dsector;
                    dflash_info->available   = true;
                }
            }
        }
    }
#endif

    return kStatus_FTFx_Success;
}

int32_t board_flash_erase(bool is_dflash, uint32_t addr, uint32_t len_bytes)
{
    status_t status;
    uint32_t primask;
    ftfx_cache_config_t *cache_cfg;

    if (is_dflash && !s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    cache_cfg = is_dflash ? &s_dflash_cache : &s_pflash_cache;

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(cache_cfg, true);

#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (is_dflash)
    {
        status = FLEXNVM_DflashErase(&s_dflash_config, addr, len_bytes, kFTFx_ApiEraseKey);
    }
    else
#endif
    {
        status = FLASH_Erase(&s_pflash_config, addr, len_bytes, kFTFx_ApiEraseKey);
    }

    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(cache_cfg, false);
    L1CACHE_CleanInvalidateCodeCacheByRange(addr, len_bytes);
    flash_exit_critical(primask);

    return status;
}

int32_t board_flash_program(bool is_dflash, uint32_t addr, const uint8_t *src, uint32_t len_bytes)
{
    status_t status;
    uint32_t primask;
    ftfx_cache_config_t *cache_cfg;

    if (is_dflash && !s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    cache_cfg = is_dflash ? &s_dflash_cache : &s_pflash_cache;

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(cache_cfg, true);

#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (is_dflash)
    {
        status = FLEXNVM_DflashProgram(&s_dflash_config, addr, (uint8_t *)src, len_bytes);
    }
    else
#endif
    {
        status = FLASH_Program(&s_pflash_config, addr, (uint8_t *)src, len_bytes);
    }

    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(cache_cfg, false);
    L1CACHE_CleanInvalidateCodeCacheByRange(addr, len_bytes);
    flash_exit_critical(primask);

    return status;
}

int32_t board_flash_verify_erase(bool is_dflash, uint32_t addr, uint32_t len_bytes)
{
    status_t status;
    uint32_t primask;

    if (is_dflash && !s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (is_dflash)
    {
        status = FLEXNVM_DflashVerifyErase(&s_dflash_config, addr, len_bytes, kFTFx_MarginValueUser);
    }
    else
#endif
    {
        status = FLASH_VerifyErase(&s_pflash_config, addr, len_bytes, kFTFx_MarginValueUser);
    }
    flash_exit_critical(primask);

    return status;
}

int32_t board_flash_verify_program(bool is_dflash,
                                   uint32_t addr,
                                   const uint8_t *expected,
                                   uint32_t len_bytes,
                                   uint32_t *fail_addr,
                                   uint32_t *fail_data)
{
    status_t status;
    uint32_t primask;

    if (is_dflash && !s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (is_dflash)
    {
        status = FLEXNVM_DflashVerifyProgram(
            &s_dflash_config, addr, len_bytes, expected, kFTFx_MarginValueUser, fail_addr, fail_data);
    }
    else
#endif
    {
        status = FLASH_VerifyProgram(
            &s_pflash_config, addr, len_bytes, expected, kFTFx_MarginValueUser, fail_addr, fail_data);
    }
    flash_exit_critical(primask);

    return status;
}
