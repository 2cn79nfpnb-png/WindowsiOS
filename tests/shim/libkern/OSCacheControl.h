/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HV_SHIM_OSCACHECONTROL_H
#define HV_SHIM_OSCACHECONTROL_H
#include <stddef.h>
void sys_icache_invalidate(void *start, size_t len);
#endif
