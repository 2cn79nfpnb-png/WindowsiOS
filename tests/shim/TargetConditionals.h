/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HV_SHIM_TARGET_CONDITIONALS_H
#define HV_SHIM_TARGET_CONDITIONALS_H
/* Host-side syntax gate only (tests/hostcheck.sh): the engine is Darwin/iOS
   code, these stubs let a Linux gcc parse it. Nothing here is compiled into a
   shipped binary. */
#define TARGET_OS_IPHONE 0
#define TARGET_OS_OSX 0
#define TARGET_OS_MAC 0
#define TARGET_OS_SIMULATOR 0
#endif
