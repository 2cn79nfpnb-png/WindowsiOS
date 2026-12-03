/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "perf_stats.h"

#include <string.h>

#include "disk.h"
#include "fb_display.h"
#include "iocache.h"
#include "machine.h"
#include "nvme.h"
#include "winvm.h"

void hv_winvm_perf_stats(HvWinPerfStats *out) {
    if (!out) return;
    memset(out, 0, sizeof *out);

    HvMachine *m = hv_winvm_machine();
    if (m) {
        out->cache_bytes = hv_machine_cache_bytes(m);
        out->jit_bytes = (uint64_t)m->jit.capacity * 4ull;
        out->jit_used_bytes = (uint64_t)m->jit.used * 4ull;
        out->full_flushes = m->stats.flush_full;
    }

    HvWinVirt *b = hv_winvm_board();
    if (b && b->fb) {
        HvFbTileStats s;
        hv_fb_display_get_tile_stats(b->fb, &s);
        out->fb_frames = s.frames;
        out->fb_full_frames = s.full_frames;
        out->fb_dirty_tiles = s.dirty_tiles;
        out->fb_rects = s.rects;
        out->fb_bytes_uploaded = s.bytes_uploaded;
        out->fb_bytes_frame = s.bytes_frame;
    }
    if (b && b->nvme0) {
        const HvNvmeBatchStats *s = hv_nvme_batch_stats(b->nvme0);
        out->nvme_cmds = s->cmds;
        out->nvme_sq_reads = s->sq_prefetch_reads;
        out->nvme_cqe_spans = s->cqe_spans;
        out->nvme_irq_notifies = s->irq_notifies;
        out->nvme_irq_saved = s->irq_saved;
    }

    HvDisk *d = hv_winvm_disk(0);
    if (d) {
        IocacheStats s;
        memset(&s, 0, sizeof s);
        hv_disk_cache_stats(d, &s);
        out->disk_cache_on = d->cache ? 1 : 0;
        out->disk_reads = s.reads;
        out->disk_read_fills = s.read_fills;
        out->disk_rmw_fills = s.rmw_fills;
        out->disk_dirty_evicts = s.dirty_evicts;
        out->disk_coalesced = s.coalesced;
        out->disk_written_bytes = s.written_bytes;
    }
}
