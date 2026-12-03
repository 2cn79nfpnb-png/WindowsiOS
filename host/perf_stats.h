/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HV_PERF_STATS_H
#define HV_PERF_STATS_H

#include <stdint.h>

/* Everything the device-side optimisations do can be checked from here: the
   translation cache's real memory cost, how much of each frame actually gets
   uploaded, how many MMIO accesses the NVMe path still makes, and whether the
   host disk cache is on and what it is doing. Read by writeDiagnosticsSnapshot;
   best effort, not synchronised with the vCPUs (same as engine_stats). */
typedef struct HvWinPerfStats {
    uint64_t cache_bytes;        /* JIT region + every index table sized from it */
    uint64_t jit_bytes;          /* the executable region alone */
    uint64_t jit_used_bytes;
    uint64_t full_flushes;

    uint64_t fb_frames;
    uint64_t fb_full_frames;
    uint64_t fb_dirty_tiles;
    uint64_t fb_rects;
    uint64_t fb_bytes_uploaded;
    uint64_t fb_bytes_frame;

    uint64_t nvme_cmds;
    uint64_t nvme_sq_reads;
    uint64_t nvme_cqe_spans;
    uint64_t nvme_irq_notifies;
    uint64_t nvme_irq_saved;

    uint64_t disk_cache_on;
    uint64_t disk_reads;
    uint64_t disk_read_fills;
    uint64_t disk_rmw_fills;
    uint64_t disk_dirty_evicts;
    uint64_t disk_coalesced;
    uint64_t disk_written_bytes;
} HvWinPerfStats;

void hv_winvm_perf_stats(HvWinPerfStats *out);

#endif
