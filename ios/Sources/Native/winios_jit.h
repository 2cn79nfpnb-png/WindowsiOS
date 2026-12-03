/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * Dual-mapped RX/RW JIT allocator for iOS 17..27 (including iOS 26/27 TXM).
 * Adapted from Henge (Leviidev/Henge, GPL-2.0-or-later).
 */
#ifndef WINIOS_JIT_H
#define WINIOS_JIT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WinIosDualMapping {
    uint8_t *rw_addr;
    uint8_t *rx_addr;
    size_t   size;
} WinIosDualMapping;

#define WINIOS_JIT_DEFAULT_BYTES ((size_t)384u << 20) /* 384 MiB */

void winios_jit_install_trap_handler(void);
bool winios_jit_is_debugger_attached(void);
bool winios_jit_acquire(size_t bytes, bool detach_after);
bool winios_jit_is_live(void);
WinIosDualMapping winios_jit_mapping(void);
void *winios_jit_guest_ram(uint64_t *out_bytes);
/* 客户机内存上限（MB）：Swift 侧按物理内存计算后下发，0 表示不限制 */
void winios_set_guest_ram_ceiling(uint64_t mb);
uint64_t winios_guest_ram_ceiling(void);
/* 会开几个 vCPU：分档要把每 CPU 64MB 的分支缓存算进总账，0 表示按 4 个算 */
void winios_set_cpu_count(uint32_t n);
/* 按机型余量与「区域 + 索引表 + 每 CPU 分支缓存」的总账推荐翻译缓存大小（字节） */
size_t winios_suggested_jit_bytes(void);
const char *winios_jit_status_text(void);
size_t winios_available_memory_bytes(void);

#ifdef __cplusplus
}
#endif

#endif
