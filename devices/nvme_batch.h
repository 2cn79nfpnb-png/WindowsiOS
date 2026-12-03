/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * NVMe completion / submission batching: pure planning logic.
 *
 * This module touches no guest memory, no machine headers and no Darwin
 * headers. All guest RAM access goes through callbacks supplied by the
 * device layer. Everything here is plain C11 and runs on the host test
 * harness unchanged.
 *
 * Coalescing rules:
 *  - SQ prefetch: collapse consecutive ring entries into at most two
 *    contiguous segments (the ring wraps at most once between head and
 *    tail), so one hv_phys_read can pull several 64B commands.
 *  - CQ writeback: group the 16B CQEs produced for one drain into at most
 *    two physical spans (the CQ ring also wraps at most once), so one
 *    hv_phys_write per span replaces one write per CQE.
 *  - Interrupts: mark every CQ dirtied during the drain; at flush each
 *    MSI-X vector fires at most once, and INTx level is recomputed once.
 *
 * The batch changes only the timing and number of memory accesses and
 * interrupt notifications. It never rewrites CQE contents, reorders
 * completions, or adds any atomicity guarantee that the per-entry path
 * did not already provide.
 */

#ifndef WINVM_NVME_BATCH_H
#define WINVM_NVME_BATCH_H

#include <stdint.h>

#define HV_NVME_BATCH_MAX 32u /* commands per prefetch chunk = 32 * 64B = 2 KB */
#define HV_NVME_BATCH_VECS 17u /* max CQ / MSI-X vectors per controller */

/* ------------------------------------------------------------------ */
/* SQ prefetch plan                                                    */
/* ------------------------------------------------------------------ */

typedef struct HvNvmeSqSeg {
    uint16_t start; /* ring position of the first entry in this segment */
    uint16_t count; /* number of 64B entries in this segment */
} HvNvmeSqSeg;

typedef struct HvNvmeSqPlan {
    HvNvmeSqSeg seg[2];
    uint16_t nseg;
    uint16_t total; /* seg[0].count + seg[1].count */
} HvNvmeSqPlan;

/*
 * Plan the next prefetch chunk for an SQ with entries `size` deep,
 * cursor at `head`, producer tail at `tail`. At most `max_count`
 * commands are scheduled; pending entries beyond that remain for the
 * next chunk. `max_count` is clamped to HV_NVME_BATCH_MAX internally.
 *
 * pending = head <= tail ? tail - head : size - head + tail
 * Segments cover exactly `total` consecutive ring slots in ring order.
 */
void hv_nvme_sq_plan(HvNvmeSqPlan *p, uint16_t head, uint16_t tail,
                      uint16_t size, uint16_t max_count);

/* ------------------------------------------------------------------ */
/* CQ writeback plan + buffered CQEs                                  */
/* ------------------------------------------------------------------ */

typedef struct HvNvmeCqeSpan {
    uint16_t start; /* ring position of the first CQE in this span */
    uint16_t count; /* number of 16B CQEs in this span */
} HvNvmeCqeSpan;

typedef struct HvNvmeCqePlan {
    HvNvmeCqeSpan span[2];
    uint16_t nspan;
    uint16_t total; /* span[0].count + span[1].count + overflow */
    uint16_t overflow; /* entries past a second wrap: written per-entry */
} HvNvmeCqePlan;

/*
 * Plan writeback spans for `n` CQEs starting at ring position `tail` in
 * a CQ of `size` entries. A ring produces at most one wrap, hence at
 * most two physically contiguous spans. Byte offset of a span's first
 * byte from the CQ base PA is `start * 16`; span length is `count * 16`.
 */
void hv_nvme_cqe_plan(HvNvmeCqePlan *p, uint16_t tail, uint16_t size,
                      uint16_t n);

/*
 * Write callback: submit `bytes` bytes at CQ-ring byte offset `offset`
 * (relative to the CQ base PA). Return 0 on success, non-zero on
 * failure. The device layer translates offset to a guest PA and calls
 * hv_phys_write.
 */
typedef int (*HvNvmePhysWriteFn)(void *opaque, uint64_t offset,
                                 const void *data, uint32_t bytes);

typedef struct HvNvmeCqeBatch {
    uint8_t data[HV_NVME_BATCH_MAX][16];
    uint16_t ring_pos[HV_NVME_BATCH_MAX];
    uint16_t count;
    uint16_t size;
    uint16_t tail; /* ring position the next add() will occupy */
} HvNvmeCqeBatch;

void hv_nvme_cqe_batch_init(HvNvmeCqeBatch *b, uint16_t tail, uint16_t size);

/*
 * Append one 16B CQE. The CQE bytes (including the phase bit baked into
 * its status word) are copied verbatim; the batch never mutates them.
 * Returns 0 on success, -1 if the batch is full.
 */
int hv_nvme_cqe_batch_add(HvNvmeCqeBatch *b, const void *cqe16);

uint16_t hv_nvme_cqe_batch_count(const HvNvmeCqeBatch *b);
uint16_t hv_nvme_cqe_batch_tail(const HvNvmeCqeBatch *b);

/*
 * Submit every buffered CQE through `fn`, one call per contiguous span.
 * Returns the number of spans written (0 if empty). On callback failure
 * the remaining entries are still attempted; the device layer decides
 * whether to abort the drain.
 */
uint16_t hv_nvme_cqe_batch_flush(HvNvmeCqeBatch *b, void *opaque,
                                 HvNvmePhysWriteFn fn);

/* ------------------------------------------------------------------ */
/* Interrupt coalescing plan                                           */
/* ------------------------------------------------------------------ */

typedef struct HvNvmeIrqPlan {
    uint16_t cqid[HV_NVME_BATCH_MAX];
    uint16_t vec[HV_NVME_BATCH_MAX];
    uint16_t ndirty;      /* distinct dirty CQs / vectors */
    uint16_t marked;      /* total post_cqe calls that requested an irq */
    int msix;             /* non-zero: MSI-X enabled, else INTx */
    uint8_t seen_vec[HV_NVME_BATCH_VECS];
} HvNvmeIrqPlan;

void hv_nvme_irq_plan_init(HvNvmeIrqPlan *p, int msix_enabled);

/*
 * Record that CQ `cqid` (MSI-X vector `vec`) produced a completion that
 * wants an interrupt. Repeated marks on the same MSI-X vector collapse
 * to one pending notify; for INTx the CQ stays pending until flush.
 */
void hv_nvme_irq_plan_mark(HvNvmeIrqPlan *p, uint16_t cqid, uint16_t vec);

uint16_t hv_nvme_irq_plan_dirty_count(const HvNvmeIrqPlan *p);
uint16_t hv_nvme_irq_plan_dirty_cqid(const HvNvmeIrqPlan *p, uint16_t i);
uint16_t hv_nvme_irq_plan_dirty_vec(const HvNvmeIrqPlan *p, uint16_t i);

/*
 * Number of interrupt notifications the coalesced flush will issue:
 * distinct MSI-X vectors, or 1 for the single INTx line when any CQ is
 * dirty.
 */
uint16_t hv_nvme_irq_plan_notifies(const HvNvmeIrqPlan *p);

/* Notifications avoided by coalescing = marked - notifies. */
uint16_t hv_nvme_irq_plan_saved(const HvNvmeIrqPlan *p);

/* ------------------------------------------------------------------ */
/* Batch statistics (exposed to the iOS diagnostic path)              */
/* ------------------------------------------------------------------ */

typedef struct HvNvmeBatchStats {
    uint64_t cmds;             /* commands processed */
    uint64_t sq_prefetch_reads; /* hv_phys_read calls for SQ prefetch */
    uint64_t cqe_spans;        /* CQ writeback spans submitted */
    uint64_t cqe_bytes;         /* CQE bytes written to guest RAM */
    uint64_t irq_notifies;      /* interrupt notifications issued */
    uint64_t irq_saved;         /* notifications coalesced away */
} HvNvmeBatchStats;

void hv_nvme_batch_stats_reset(HvNvmeBatchStats *s);
void hv_nvme_batch_stats_add(HvNvmeBatchStats *dst,
                              const HvNvmeBatchStats *src);

#endif /* WINVM_NVME_BATCH_H */
