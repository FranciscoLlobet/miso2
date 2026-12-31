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

static bool s_pflash_ready  = false;
static bool s_dflash_ready  = false;
static bool s_flexram_ready = false;
static bool s_eeprom_ready  = false;

static uint32_t s_flexram_base = 0U;
static uint32_t s_flexram_size = 0U;
static uint32_t s_eeprom_size  = 0U;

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

/* =========================================================================
 * Controller initialization
 * ========================================================================= */

int32_t board_ftfc_init(board_ftfc_info_t *info)
{
    status_t status;

    memset(&s_pflash_config, 0, sizeof(s_pflash_config));
    memset(&s_dflash_config, 0, sizeof(s_dflash_config));
    memset(&s_pflash_cache, 0, sizeof(s_pflash_cache));
    memset(&s_dflash_cache, 0, sizeof(s_dflash_cache));

    s_pflash_ready  = false;
    s_dflash_ready  = false;
    s_flexram_ready = false;
    s_eeprom_ready  = false;
    s_flexram_base  = 0U;
    s_flexram_size  = 0U;
    s_eeprom_size   = 0U;

    if (info != NULL)
    {
        memset(info, 0, sizeof(*info));
    }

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

    {
        uint32_t base   = 0U;
        uint32_t total  = 0U;
        uint32_t sector = 0U;
        uint32_t frbase = 0U;
        uint32_t frsize = 0U;

        (void)FLASH_GetProperty(&s_pflash_config, kFLASH_PropertyPflash0BlockBaseAddr, &base);
        (void)FLASH_GetProperty(&s_pflash_config, kFLASH_PropertyPflash0TotalSize, &total);
        (void)FLASH_GetProperty(&s_pflash_config, kFLASH_PropertyPflash0SectorSize, &sector);
        (void)FLASH_GetProperty(&s_pflash_config, kFLASH_PropertyFlexRamBlockBaseAddr, &frbase);
        (void)FLASH_GetProperty(&s_pflash_config, kFLASH_PropertyFlexRamTotalSize, &frsize);

        s_pflash_ready = (total > 0U);
        if (frsize > 0U)
        {
            s_flexram_base  = frbase;
            s_flexram_size  = frsize;
            s_flexram_ready = true;
        }

        if (info != NULL)
        {
            info->pflash.base        = base;
            info->pflash.total_size  = total;
            info->pflash.sector_size = sector;
            info->pflash.available   = s_pflash_ready;

            info->flexram.base       = s_flexram_base;
            info->flexram.total_size = s_flexram_size;
            info->flexram.available  = s_flexram_ready;
        }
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
            uint32_t frbase  = 0U;
            uint32_t frsize  = 0U;
            uint32_t eesize  = 0U;

            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyDflashBlockBaseAddr, &dbase);
            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyDflashTotalSize, &dtotal);
            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyDflashSectorSize, &dsector);
            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyFlexRamBlockBaseAddr, &frbase);
            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyFlexRamTotalSize, &frsize);
            (void)FLEXNVM_GetProperty(&s_dflash_config, kFLEXNVM_PropertyEepromTotalSize, &eesize);

            if ((dtotal > 0U) && (dtotal != 0xFFFFFFFFU))
            {
                s_dflash_ready = true;
                if (info != NULL)
                {
                    info->dflash.base        = dbase;
                    info->dflash.total_size  = dtotal;
                    info->dflash.sector_size = dsector;
                    info->dflash.available   = true;
                }
            }

            if (frsize > 0U)
            {
                s_flexram_base  = frbase;
                s_flexram_size  = frsize;
                s_flexram_ready = true;
                if (info != NULL)
                {
                    info->flexram.base       = frbase;
                    info->flexram.total_size = frsize;
                    info->flexram.available  = true;
                }
            }

            if ((eesize > 0U) && (eesize != 0xFFFFU) && s_flexram_ready)
            {
                s_eeprom_size  = eesize;
                s_eeprom_ready = true;
                if (info != NULL)
                {
                    info->eeprom.base       = s_flexram_base;
                    info->eeprom.total_size = eesize;
                    info->eeprom.available  = true;
                }
            }
        }
    }
#endif

    return kStatus_FTFx_Success;
}

/* =========================================================================
 * Program Flash (PFlash)
 * ========================================================================= */

int32_t board_pflash_erase(uint32_t addr, uint32_t len_bytes)
{
    status_t status;
    uint32_t primask;

    if (!s_pflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_pflash_cache, true);
    status = FLASH_Erase(&s_pflash_config, addr, len_bytes, kFTFx_ApiEraseKey);
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_pflash_cache, false);
    L1CACHE_CleanInvalidateCodeCacheByRange(addr, len_bytes);
    flash_exit_critical(primask);

    return status;
}

int32_t board_pflash_program(uint32_t addr, const uint8_t *src, uint32_t len_bytes)
{
    status_t status;
    uint32_t primask;

    if (!s_pflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_pflash_cache, true);
    status = FLASH_Program(&s_pflash_config, addr, (uint8_t *)src, len_bytes);
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_pflash_cache, false);
    L1CACHE_CleanInvalidateCodeCacheByRange(addr, len_bytes);
    flash_exit_critical(primask);

    return status;
}

int32_t board_pflash_program_section(uint32_t addr, const uint8_t *src, uint32_t len_bytes)
{
#if defined(FSL_FEATURE_FLASH_HAS_PROGRAM_SECTION_CMD) && FSL_FEATURE_FLASH_HAS_PROGRAM_SECTION_CMD
    status_t status;
    uint32_t primask;

    if (!s_pflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_pflash_cache, true);
    status = FLASH_ProgramSection(&s_pflash_config, addr, (uint8_t *)src, len_bytes);
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_pflash_cache, false);
    L1CACHE_CleanInvalidateCodeCacheByRange(addr, len_bytes);
    flash_exit_critical(primask);

    return status;
#else
    (void)addr;
    (void)src;
    (void)len_bytes;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_pflash_verify_erase(uint32_t addr, uint32_t len_bytes)
{
    status_t status;
    uint32_t primask;

    if (!s_pflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    status  = FLASH_VerifyErase(&s_pflash_config, addr, len_bytes, kFTFx_MarginValueUser);
    flash_exit_critical(primask);

    return status;
}

int32_t board_pflash_verify_program(uint32_t addr,
                                    const uint8_t *expected,
                                    uint32_t len_bytes,
                                    uint32_t *fail_addr,
                                    uint32_t *fail_data)
{
    status_t status;
    uint32_t primask;

    if (!s_pflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    status  = FLASH_VerifyProgram(
        &s_pflash_config, addr, len_bytes, expected, kFTFx_MarginValueUser, fail_addr, fail_data);
    flash_exit_critical(primask);

    return status;
}

int32_t board_pflash_get_protection(uint32_t *prot_mask)
{
    pflash_prot_status_t prot;
    status_t status;

    if (prot_mask == NULL)
    {
        return kStatus_FTFx_InvalidArgument;
    }
    if (!s_pflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    memset(&prot, 0, sizeof(prot));
    status = FLASH_PflashGetProtection(&s_pflash_config, &prot);
    if (status == kStatus_FTFx_Success)
    {
        *prot_mask = prot.protl;
    }
    return status;
}

int32_t board_pflash_set_protection(uint32_t prot_mask)
{
    pflash_prot_status_t prot;

    if (!s_pflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    memset(&prot, 0, sizeof(prot));
    prot.protl = prot_mask;
    return FLASH_PflashSetProtection(&s_pflash_config, &prot);
}

/* =========================================================================
 * Data Flash (FlexNVM DFlash)
 * ========================================================================= */

int32_t board_dflash_erase(uint32_t addr, uint32_t len_bytes)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    status_t status;
    uint32_t primask;

    if (!s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_dflash_cache, true);
    status = FLEXNVM_DflashErase(&s_dflash_config, addr, len_bytes, kFTFx_ApiEraseKey);
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_dflash_cache, false);
    L1CACHE_CleanInvalidateCodeCacheByRange(addr, len_bytes);
    flash_exit_critical(primask);

    return status;
#else
    (void)addr;
    (void)len_bytes;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_dflash_program(uint32_t addr, const uint8_t *src, uint32_t len_bytes)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    status_t status;
    uint32_t primask;

    if (!s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_dflash_cache, true);
    status = FLEXNVM_DflashProgram(&s_dflash_config, addr, (uint8_t *)src, len_bytes);
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_dflash_cache, false);
    L1CACHE_CleanInvalidateCodeCacheByRange(addr, len_bytes);
    flash_exit_critical(primask);

    return status;
#else
    (void)addr;
    (void)src;
    (void)len_bytes;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_dflash_program_section(uint32_t addr, const uint8_t *src, uint32_t len_bytes)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM && \
    defined(FSL_FEATURE_FLASH_HAS_PROGRAM_SECTION_CMD) && FSL_FEATURE_FLASH_HAS_PROGRAM_SECTION_CMD
    status_t status;
    uint32_t primask;

    if (!s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_dflash_cache, true);
    status = FLEXNVM_DflashProgramSection(&s_dflash_config, addr, (uint8_t *)src, len_bytes);
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_dflash_cache, false);
    L1CACHE_CleanInvalidateCodeCacheByRange(addr, len_bytes);
    flash_exit_critical(primask);

    return status;
#else
    (void)addr;
    (void)src;
    (void)len_bytes;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_dflash_verify_erase(uint32_t addr, uint32_t len_bytes)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    status_t status;
    uint32_t primask;

    if (!s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    status  = FLEXNVM_DflashVerifyErase(&s_dflash_config, addr, len_bytes, kFTFx_MarginValueUser);
    flash_exit_critical(primask);

    return status;
#else
    (void)addr;
    (void)len_bytes;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_dflash_verify_program(uint32_t addr,
                                    const uint8_t *expected,
                                    uint32_t len_bytes,
                                    uint32_t *fail_addr,
                                    uint32_t *fail_data)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    status_t status;
    uint32_t primask;

    if (!s_dflash_ready)
    {
        return kStatus_FTFx_AddressError;
    }

    primask = flash_enter_critical();
    status  = FLEXNVM_DflashVerifyProgram(
        &s_dflash_config, addr, len_bytes, expected, kFTFx_MarginValueUser, fail_addr, fail_data);
    flash_exit_critical(primask);

    return status;
#else
    (void)addr;
    (void)expected;
    (void)len_bytes;
    (void)fail_addr;
    (void)fail_data;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_dflash_get_protection(uint8_t *prot_mask)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (!s_dflash_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }
    return FLEXNVM_DflashGetProtection(&s_dflash_config, prot_mask);
#else
    (void)prot_mask;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_dflash_set_protection(uint8_t prot_mask)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (!s_dflash_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }
    return FLEXNVM_DflashSetProtection(&s_dflash_config, prot_mask);
#else
    (void)prot_mask;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

/* =========================================================================
 * FlexRAM (Traditional RAM mode)
 * ========================================================================= */

board_flexram_mode_t board_flexram_get_mode(void)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_RAM) && FSL_FEATURE_FLASH_HAS_FLEX_RAM
    uint8_t fcnfg = FTFx->FCNFG;
    if ((fcnfg & FTFx_FCNFG_RAMRDY_MASK) != 0U)
    {
        return BOARD_FLEXRAM_MODE_RAM;
    }
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if ((fcnfg & FTFx_FCNFG_EEERDY_MASK) != 0U)
    {
        return BOARD_FLEXRAM_MODE_EEPROM;
    }
#endif
#endif
    return BOARD_FLEXRAM_MODE_UNKNOWN;
}

int32_t board_flexram_set_ram_mode(void)
{
#if defined(FSL_FEATURE_FLASH_HAS_SET_FLEXRAM_FUNCTION_CMD) && FSL_FEATURE_FLASH_HAS_SET_FLEXRAM_FUNCTION_CMD
    status_t status = kStatus_FTFx_Success;
    uint32_t primask;

    if (!s_flexram_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }

    if ((FTFx->FCNFG & FTFx_FCNFG_RAMRDY_MASK) != 0U)
    {
        return kStatus_FTFx_Success;
    }

    primask = flash_enter_critical();
    status  = FLASH_SetFlexramFunction(&s_pflash_config, kFTFx_FlexramFuncOptAvailableAsRam);
    if (status == kStatus_FTFx_Success)
    {
        while ((FTFx->FCNFG & FTFx_FCNFG_RAMRDY_MASK) == 0U)
        {
        }
        L1CACHE_CleanInvalidateCodeCacheByRange(s_flexram_base, s_flexram_size);
    }
    flash_exit_critical(primask);

    return status;
#else
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_flexram_write(uint32_t addr, const uint8_t *src, uint32_t len_bytes)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_RAM) && FSL_FEATURE_FLASH_HAS_FLEX_RAM
    if ((src == NULL) && (len_bytes > 0U))
    {
        return kStatus_FTFx_InvalidArgument;
    }
    if (!s_flexram_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }
    if (len_bytes == 0U)
    {
        return kStatus_FTFx_Success;
    }
    if ((addr < s_flexram_base) || (len_bytes > s_flexram_size) ||
        ((addr - s_flexram_base) > (s_flexram_size - len_bytes)))
    {
        return kStatus_FTFx_AddressError;
    }
    if ((FTFx->FCNFG & FTFx_FCNFG_RAMRDY_MASK) == 0U)
    {
        return kStatus_FTFx_SetFlexramAsRamError;
    }

    while (len_bytes > 0U)
    {
        if (((addr & 0x3U) == 0U) && (((uintptr_t)src & 0x3U) == 0U) && (len_bytes >= 4U))
        {
            *(volatile uint32_t *)addr = *(const uint32_t *)src;
            addr += 4U;
            src += 4U;
            len_bytes -= 4U;
        }
        else if (((addr & 0x1U) == 0U) && (((uintptr_t)src & 0x1U) == 0U) && (len_bytes >= 2U))
        {
            *(volatile uint16_t *)addr = *(const uint16_t *)src;
            addr += 2U;
            src += 2U;
            len_bytes -= 2U;
        }
        else
        {
            *(volatile uint8_t *)addr = *src;
            addr += 1U;
            src += 1U;
            len_bytes -= 1U;
        }

        if ((FTFx->FSTAT & FTFx_FSTAT_FPVIOL_MASK) != 0U)
        {
            return kStatus_FTFx_ProtectionViolation;
        }
    }

    __DSB();
    return kStatus_FTFx_Success;
#else
    (void)addr;
    (void)src;
    (void)len_bytes;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

/* =========================================================================
 * Emulated EEPROM (FlexRAM backed by FlexNVM)
 * ========================================================================= */

int32_t board_eeprom_set_eeprom_mode(void)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM && \
    defined(FSL_FEATURE_FLASH_HAS_SET_FLEXRAM_FUNCTION_CMD) && FSL_FEATURE_FLASH_HAS_SET_FLEXRAM_FUNCTION_CMD
    status_t status = kStatus_FTFx_Success;
    uint32_t primask;

    if (!s_eeprom_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }

    if ((FTFx->FCNFG & FTFx_FCNFG_EEERDY_MASK) != 0U)
    {
        return kStatus_FTFx_Success;
    }

    primask = flash_enter_critical();
    status  = FLEXNVM_SetFlexramFunction(&s_dflash_config, kFTFx_FlexramFuncOptAvailableForEeprom);
    if (status == kStatus_FTFx_Success)
    {
        while ((FTFx->FCNFG & FTFx_FCNFG_EEERDY_MASK) == 0U)
        {
        }
        L1CACHE_CleanInvalidateCodeCacheByRange(s_flexram_base, s_eeprom_size);
    }
    flash_exit_critical(primask);

    return status;
#else
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_eeprom_partition(bool load_on_reset, uint8_t eeesize_code, uint8_t depart_code)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    status_t status;
    uint32_t primask;
    ftfx_partition_flexram_load_opt_t opt = load_on_reset
                                                ? kFTFx_PartitionFlexramLoadOptLoadedWithValidEepromData
                                                : kFTFx_PartitionFlexramLoadOptNotLoaded;

    primask = flash_enter_critical();
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_dflash_cache, true);
#if defined(FTFC_FCSESTAT_SB_MASK)
    status = FLEXNVM_ProgramPartition_CSE(&s_dflash_config, opt, eeesize_code, depart_code, 0U, 0U);
#else
    status = FLEXNVM_ProgramPartition(&s_dflash_config, opt, eeesize_code, depart_code);
#endif
    (void)FTFx_CACHE_ClearCachePrefetchSpeculation(&s_dflash_cache, false);
    flash_exit_critical(primask);

    if (status == kStatus_FTFx_Success)
    {
        /* New partition sizes take effect after a system reset. */
        s_dflash_ready = false;
        s_eeprom_ready = false;
        s_eeprom_size  = 0U;
    }

    return status;
#else
    (void)load_on_reset;
    (void)eeesize_code;
    (void)depart_code;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_eeprom_write(uint32_t addr, const uint8_t *src, uint32_t len_bytes)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if ((src == NULL) && (len_bytes > 0U))
    {
        return kStatus_FTFx_InvalidArgument;
    }
    if (!s_eeprom_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }
    if (len_bytes == 0U)
    {
        return kStatus_FTFx_Success;
    }
    if ((addr < s_flexram_base) || (len_bytes > s_eeprom_size) ||
        ((addr - s_flexram_base) > (s_eeprom_size - len_bytes)))
    {
        return kStatus_FTFx_AddressError;
    }
    /* Require explicit EEPROM mode so EEPROM writes never silently flip FlexRAM out of RAM mode. */
    if ((FTFx->FCNFG & FTFx_FCNFG_EEERDY_MASK) == 0U)
    {
        return kStatus_FTFx_SetFlexramAsEepromError;
    }

    /* FLEXNVM_EepromWrite writes 4/2/1-byte chunks and polls FCNFG[EEERDY] per write. */
    return FLEXNVM_EepromWrite(&s_dflash_config, addr, (uint8_t *)src, len_bytes);
#else
    (void)addr;
    (void)src;
    (void)len_bytes;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_eeprom_qw_enable(uint16_t qw_size_bytes)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM && \
    defined(FSL_FEATURE_FLASH_IS_FTFC) && FSL_FEATURE_FLASH_IS_FTFC
    status_t status;
    uint32_t primask;

    if (!s_eeprom_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }

    primask = flash_enter_critical();
    status  = FLEXNVM_SetFlexramFunction_QuickWrite(
        &s_dflash_config, kFTFx_FlexramFuncOptAvailableForEepromQuickWrite, qw_size_bytes, NULL);
    flash_exit_critical(primask);

    return status;
#else
    (void)qw_size_bytes;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_eeprom_qw_status(board_eeprom_qw_status_t *out_status)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM && \
    defined(FSL_FEATURE_FLASH_IS_FTFC) && FSL_FEATURE_FLASH_IS_FTFC
    status_t status;
    uint32_t primask;
    ftfx_flexram_eeprom_qw_status qw;

    if (out_status == NULL)
    {
        return kStatus_FTFx_InvalidArgument;
    }
    if (!s_eeprom_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }

    memset(&qw, 0, sizeof(qw));
    primask = flash_enter_critical();
    status  = FLEXNVM_SetFlexramFunction_QuickWrite(
        &s_dflash_config, kFTFx_FlexramFuncOptEepromQuickWriteStatus, 0U, &qw);
    flash_exit_critical(primask);

    if (status == kStatus_FTFx_Success)
    {
        out_status->brownout_status             = (uint8_t)qw.brownoutStatus;
        out_status->records_require_maintenance = qw.recordsRequireMaintenanceCount;
        out_status->sector_erase_count          = qw.sectorEraseCount;
    }
    return status;
#else
    (void)out_status;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_eeprom_qw_recover(void)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM && \
    defined(FSL_FEATURE_FLASH_IS_FTFC) && FSL_FEATURE_FLASH_IS_FTFC
    status_t status;
    uint32_t primask;

    if (!s_eeprom_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }

    primask = flash_enter_critical();
    status  = FLEXNVM_SetFlexramFunction_QuickWrite(
        &s_dflash_config, kFTFx_FlexramFuncOptEepromQuickWriteRecovery, 0U, NULL);
    flash_exit_critical(primask);

    return status;
#else
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_eeprom_get_protection(uint8_t *prot_mask)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (!s_eeprom_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }
    return FLEXNVM_EepromGetProtection(&s_dflash_config, prot_mask);
#else
    (void)prot_mask;
    return kStatus_FTFx_CommandNotSupported;
#endif
}

int32_t board_eeprom_set_protection(uint8_t prot_mask)
{
#if defined(FSL_FEATURE_FLASH_HAS_FLEX_NVM) && FSL_FEATURE_FLASH_HAS_FLEX_NVM
    if (!s_eeprom_ready)
    {
        return kStatus_FTFx_CommandNotSupported;
    }
    return FLEXNVM_EepromSetProtection(&s_dflash_config, prot_mask);
#else
    (void)prot_mask;
    return kStatus_FTFx_CommandNotSupported;
#endif
}
