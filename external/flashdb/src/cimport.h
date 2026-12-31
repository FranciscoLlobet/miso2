/*
 * Freestanding picolibc compatibility header for Zig @cImport of FlashDB.
 */
#ifndef FLASHDB_CIMPORT_H_
#define FLASHDB_CIMPORT_H_

#if defined(__STDC_HOSTED__) && (__STDC_HOSTED__ == 0)
#ifndef _WINT_T
#define _WINT_T
typedef unsigned int wint_t;
#endif
#include <sys/cdefs.h>
#undef __picolibc_deprecated
#define __picolibc_deprecated(m)
#endif

#include <flashdb.h>

#endif /* FLASHDB_CIMPORT_H_ */
