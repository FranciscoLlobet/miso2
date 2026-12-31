/*
 * Freestanding picolibc compatibility header for Zig @cImport of Mbed TLS 4.x
 * and TF-PSA-Crypto.
 */
#ifndef MBEDTLS_MISO_CIMPORT_H_
#define MBEDTLS_MISO_CIMPORT_H_

#if defined(__STDC_HOSTED__) && (__STDC_HOSTED__ == 0)
#ifndef _WINT_T
#define _WINT_T
typedef unsigned int wint_t;
#endif
#include <sys/cdefs.h>
#undef __picolibc_deprecated
#define __picolibc_deprecated(m)
#endif

#include <mbedtls/build_info.h>
#include <mbedtls/platform.h>
#include <mbedtls/platform_time.h>
#include <mbedtls/platform_util.h>
#include <mbedtls/memory_buffer_alloc.h>
#include <mbedtls/threading.h>
#include <mbedtls/version.h>
#include <mbedtls/error.h>
#include <mbedtls/debug.h>
#include <mbedtls/base64.h>
#include <mbedtls/x509.h>
#include <mbedtls/x509_crt.h>
#include <mbedtls/x509_crl.h>
#include <mbedtls/pk.h>
#include <mbedtls/ssl.h>
#include <psa/crypto.h>

#endif /* MBEDTLS_MISO_CIMPORT_H_ */
