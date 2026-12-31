/*
 * Copyright 2026 Francisco Llobet-Blandino
 *
 * SPDX-License-Identifier: Apache-2.0
 *
 * Zero-dynamic-allocation CMSIS-RTOS2 / RTX5 threading primitives for Mbed TLS 4.x
 * (`MBEDTLS_THREADING_ALT`) on FRDM-MCXE247.
 *
 * Control blocks (`osRtxMutex_t`, `osRtxSemaphore_t`) are embedded inline inside
 * Mbed TLS's threading structs so creating Mbed TLS mutexes never consumes RTX5's
 * global dynamic pool (`OS_DYNAMIC_MEM_SIZE`).
 */

#ifndef MBEDTLS_THREADING_ALT_H_
#define MBEDTLS_THREADING_ALT_H_

#include <stdint.h>
#include "cmsis_os2.h"
#include "rtx_os.h"

typedef struct mbedtls_platform_mutex_t {
    osMutexId_t id;
    osRtxMutex_t cb;
} mbedtls_platform_mutex_t;

typedef struct mbedtls_platform_condition_variable_t {
    osSemaphoreId_t sem;
    osRtxSemaphore_t sem_cb;
    volatile uint32_t waiters;
} mbedtls_platform_condition_variable_t;

#endif /* MBEDTLS_THREADING_ALT_H_ */
