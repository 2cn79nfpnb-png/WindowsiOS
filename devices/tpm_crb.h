/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef HV_TPM_CRB_H
#define HV_TPM_CRB_H

#include <stdint.h>

#include "machine.h"

/*
 * Experimental, optional TPM2 CRB stub (PTP TPM2 Interface, MMIO polling mode).
 *
 * This is NOT a real TPM: no endorsement/attestation keys, no NV storage, no
 * real PCR measurements, no key export. It only answers the minimal command
 * subset a presence/capability probe issues; every other command returns
 * TPM_RC_FAILURE. Enable with HV_TPM=1; disabled by default.
 */
typedef struct HvTpmCrb HvTpmCrb;

struct HvTpmCrb {
    HvMachine *m;
    uint64_t pa;

    uint32_t loc_state;
    uint32_t loc_sts;
    uint32_t intf_id;
    uint32_t ctrl_req;
    uint32_t ctrl_sts;
    uint32_t cancel;
    uint32_t start;
    uint32_t int_enable;
    uint32_t int_sts;
    uint32_t cmd_size;
    uint64_t cmd_addr;
    uint32_t rsp_size;
    uint64_t rsp_addr;

    uint8_t buf[0x1000];
    uint32_t rsp_used;
    uint32_t invokes;
};

HvTpmCrb *hv_tpm_crb_create(HvMachine *m, uint64_t pa);

#endif
