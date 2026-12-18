/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "tpm_crb.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* CRB register offsets (TCG PTP, CRB interface) */
#define R_CRB_LOC_STATE      0x00
#define R_CRB_LOC_CTRL       0x08
#define R_CRB_LOC_STS        0x0C
#define R_CRB_INTF_ID       0x30
#define R_CRB_CTRL_EXT       0x38
#define R_CRB_CTRL_REQ       0x40
#define R_CRB_CTRL_STS       0x44
#define R_CRB_CTRL_CANCEL    0x48
#define R_CRB_CTRL_START     0x4C
#define R_CRB_INT_ENABLE     0x50
#define R_CRB_INT_STS        0x54
#define R_CRB_CTRL_CMD_SIZE  0x58
#define R_CRB_CTRL_CMD_LADDR 0x5C
#define R_CRB_CTRL_CMD_HADDR 0x60
#define R_CRB_CTRL_RSP_SIZE  0x64
#define R_CRB_CTRL_RSP_ADDR  0x68
#define R_CRB_CTRL_RSP_HADDR 0x6C
#define R_CRB_DATA_BUFFER    0x80

#define LOC_STATE_ESTB    (1u << 0)
#define LOC_STATE_ASSIGNED (1u << 1)
#define LOC_STATE_VALID   (1u << 7)
#define LOC_CTRL_REQUEST  (1u << 0)
#define LOC_CTRL_RELINQ   (1u << 1)

#define CTRL_REQ_GO_READY (1u << 0)
#define CTRL_REQ_GO_IDLE   (1u << 1)
#define CTRL_STS_ERR       (1u << 0)
#define CTRL_STS_IDLE      (1u << 1)
#define CTRL_START_CMD     (1u << 0)

/* TPM2 command/response codes and tags */
#define TPM_ST_NO_SESSIONS 0x8001
#define TPM_RC_SUCCESS     0x00000000
#define TPM_RC_FAILURE     0x00000101
#define TPM_RC_VALUE       0x00000100

#define CC_Startup        0x00000144
#define CC_Shutdown      0x00000145
#define CC_SelfTest      0x00000143
#define CC_GetCapability 0x0000017A
#define CC_GetRandom     0x0000017B

#define TPM_CAP_TPM_PROPERTIES 0x00000006

#define PT_MANUFACTURER      0x100
#define PT_YEAR              0x101
#define PT_REVISION          0x102
#define PT_FIRMWARE_VERSION  0x103
#define PT_INPUT_BUFFER      0x104
#define PT_OUTPUT_BUFFER     0x105
#define PT_HASH_ALGORITHMS   0x106
#define PT_PCR_COUNT         0x107

#define CRB_BUF_SIZE 0x1000

static uint16_t be16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static uint32_t be32(const uint8_t *p) {
    return (uint32_t)(((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
                      ((uint32_t)p[2] << 8) | p[3]);
}

static void put_be16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static void put_be32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v;
}

static uint32_t tpm_property_value(uint32_t property, int *known) {
    *known = 1;
    switch (property) {
    case PT_MANUFACTURER:     return 0x57494e49u; /* "WINI" */
    case PT_YEAR:             return 2026u;
    case PT_REVISION:         return 0x0100u;
    case PT_FIRMWARE_VERSION: return 0x00010000u;
    case PT_INPUT_BUFFER:     return 1024u;
    case PT_OUTPUT_BUFFER:    return 1024u;
    case PT_HASH_ALGORITHMS:  return 0x00000001u; /* SHA1 */
    case PT_PCR_COUNT:        return 24u;
    default:
        *known = 0;
        return 0;
    }
}

static uint32_t xorshift32(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *state = x;
    return x;
}

/*
 * Run the staged command from s->buf, build the response in a scratch array,
 * then mirror it back into s->buf and set s->rsp_size.
 */
static void tpm_invoke(HvTpmCrb *s) {
    uint8_t resp[CRB_BUF_SIZE];
    memset(resp, 0, sizeof resp);

    uint32_t rc = TPM_RC_FAILURE;
    uint32_t resp_len = 10;
    uint16_t tag = be16(s->buf);

    if (s->cmd_size >= 12 && s->cmd_size <= 0x800) {
        uint32_t code = be32(s->buf + 6);
        switch (code) {
        case CC_Startup:
        case CC_Shutdown:
            rc = TPM_RC_SUCCESS;
            resp_len = 10;
            break;
        case CC_SelfTest:
            rc = TPM_RC_SUCCESS;
            resp_len = 10;
            break;
        case CC_GetRandom: {
            uint16_t req = be16(s->buf + 12);
            if (req > 32) req = 32;
            uint32_t seed = 0x9e3779b9u ^ (s->invokes * 2654435761u);
            put_be16(resp + 10, req);
            for (uint16_t i = 0; i < req; i++)
                resp[12 + i] = (uint8_t)xorshift32(&seed);
            rc = TPM_RC_SUCCESS;
            resp_len = 12 + req;
            break;
        }
        case CC_GetCapability: {
            if (s->cmd_size < 24) break;
            uint32_t capability = be32(s->buf + 12);
            uint32_t property = be32(s->buf + 16);
            uint32_t count = be32(s->buf + 20);
            if (capability != TPM_CAP_TPM_PROPERTIES) break;
            if (count == 0 || count > 4) count = 1;
            int known;
            uint32_t value = tpm_property_value(property, &known);
            if (!known) { rc = TPM_RC_VALUE; break; }
            resp[10] = 0; /* moreData */
            put_be32(resp + 11, capability);
            put_be32(resp + 15, property);
            put_be32(resp + 19, count);
            put_be32(resp + 23, count); /* TPML count prefix */
            for (uint32_t i = 0; i < count; i++) {
                put_be32(resp + 27 + i * 8, property);
                put_be32(resp + 31 + i * 8, value);
            }
            rc = TPM_RC_SUCCESS;
            resp_len = 27 + count * 8;
            break;
        }
        default:
            break;
        }
    }

    put_be16(resp, tag == 0x8002u ? 0x8002u : TPM_ST_NO_SESSIONS);
    put_be32(resp + 2, resp_len);
    put_be32(resp + 6, rc);

    memcpy(s->buf, resp, resp_len);
    s->rsp_size = resp_len;
    s->rsp_used = resp_len;
    s->invokes++;
}

static uint64_t crb_read(HvTpmCrb *s, uint64_t off, unsigned len) {
    uint64_t val = 0;
    switch (off) {
    case R_CRB_LOC_STATE:
        val = LOC_STATE_ESTB | LOC_STATE_ASSIGNED | LOC_STATE_VALID;
        break;
    case R_CRB_LOC_CTRL:
        val = 0;
        break;
    case R_CRB_LOC_STS:
        val = s->loc_sts;
        break;
    case R_CRB_INTF_ID:
        val = s->intf_id;
        break;
    case R_CRB_CTRL_EXT:
        val = 0;
        break;
    case R_CRB_CTRL_REQ:
        val = s->ctrl_req;
        break;
    case R_CRB_CTRL_STS:
        val = s->ctrl_sts;
        break;
    case R_CRB_CTRL_CANCEL:
        val = s->cancel;
        break;
    case R_CRB_CTRL_START:
        val = s->start;
        break;
    case R_CRB_INT_ENABLE:
        val = s->int_enable;
        break;
    case R_CRB_INT_STS:
        val = s->int_sts;
        break;
    case R_CRB_CTRL_CMD_SIZE:
        val = s->cmd_size;
        break;
    case R_CRB_CTRL_CMD_LADDR:
        val = (uint32_t)s->cmd_addr;
        break;
    case R_CRB_CTRL_CMD_HADDR:
        val = (uint32_t)(s->cmd_addr >> 32);
        break;
    case R_CRB_CTRL_RSP_SIZE:
        val = s->rsp_size;
        break;
    case R_CRB_CTRL_RSP_ADDR:
        val = (uint32_t)s->rsp_addr;
        break;
    case R_CRB_CTRL_RSP_HADDR:
        val = (uint32_t)(s->rsp_addr >> 32);
        break;
    default:
        if (off >= R_CRB_DATA_BUFFER && off + len <= CRB_BUF_SIZE) {
            uint64_t v = 0;
            for (unsigned i = 0; i < len; i++)
                v |= (uint64_t)s->buf[off - R_CRB_DATA_BUFFER + i] << (8 * i);
            val = v;
        }
        break;
    }
    return val;
}

static void crb_write(HvTpmCrb *s, uint64_t off, uint64_t v, unsigned len) {
    (void)len;
    switch (off) {
    case R_CRB_LOC_CTRL:
        if (v & LOC_CTRL_REQUEST) s->loc_state |= LOC_STATE_ASSIGNED;
        if (v & LOC_CTRL_RELINQ) s->loc_state &= ~LOC_STATE_ASSIGNED;
        break;
    case R_CRB_LOC_STS:
        break;
    case R_CRB_CTRL_REQ:
        s->ctrl_req = (uint32_t)v;
        if (v & CTRL_REQ_GO_READY) {
            s->ctrl_sts &= ~CTRL_STS_IDLE;
            s->ctrl_sts &= ~CTRL_STS_ERR;
        }
        if (v & CTRL_REQ_GO_IDLE) s->ctrl_sts |= CTRL_STS_IDLE;
        break;
    case R_CRB_CTRL_CANCEL:
        s->cancel = (uint32_t)v;
        if (v == 1u) s->ctrl_sts |= CTRL_STS_ERR;
        break;
    case R_CRB_CTRL_START:
        s->start = (uint32_t)v;
        if (v & CTRL_START_CMD) {
            tpm_invoke(s);
            s->ctrl_sts |= CTRL_STS_IDLE;
            s->start = 0;
        }
        break;
    case R_CRB_INT_ENABLE:
        s->int_enable = (uint32_t)v;
        break;
    case R_CRB_INT_STS:
        s->int_sts = (uint32_t)v;
        break;
    case R_CRB_CTRL_CMD_SIZE:
        s->cmd_size = (uint32_t)v;
        break;
    case R_CRB_CTRL_CMD_LADDR:
        s->cmd_addr = (s->cmd_addr & 0xffffffff00000000ull) | (uint64_t)v;
        break;
    case R_CRB_CTRL_CMD_HADDR:
        s->cmd_addr = (s->cmd_addr & 0xffffffffull) | ((uint64_t)v << 32);
        break;
    case R_CRB_CTRL_RSP_SIZE:
        s->rsp_size = (uint32_t)v;
        break;
    case R_CRB_CTRL_RSP_ADDR:
        s->rsp_addr = (s->rsp_addr & 0xffffffff00000000ull) | (uint64_t)v;
        break;
    case R_CRB_CTRL_RSP_HADDR:
        s->rsp_addr = (s->rsp_addr & 0xffffffffull) | ((uint64_t)v << 32);
        break;
    default:
        if (off >= R_CRB_DATA_BUFFER && off + len <= CRB_BUF_SIZE) {
            for (unsigned i = 0; i < len; i++)
                s->buf[off - R_CRB_DATA_BUFFER + i] = (uint8_t)(v >> (8 * i));
        }
        break;
    }
}

static uint64_t tpm_read_cb(void *opaque, uint64_t off, unsigned size) {
    return crb_read((HvTpmCrb *)opaque, off, size);
}

static void tpm_write_cb(void *opaque, uint64_t off, uint64_t v, unsigned size) {
    crb_write((HvTpmCrb *)opaque, off, v, size);
}

HvTpmCrb *hv_tpm_crb_create(HvMachine *m, uint64_t pa) {
    HvTpmCrb *s = calloc(1, sizeof *s);
    if (!s) return NULL;
    s->m = m;
    s->pa = pa;

    s->intf_id = (1u << 0)  /* InterfaceType: CRB active */
               | (1u << 2)  /* InterfaceVersion */
               | (1u << 8)  /* CapLocality */
               | (1u << 9)  /* CapCRBIdleBypass */
               | (3u << 11) /* CapDataXferSizeSupport: max 1024 B */
               | (1u << 14) /* CapCRB */
               | (1u << 17);/* InterfaceSelector: CRB */
    s->loc_state = LOC_STATE_ESTB | LOC_STATE_ASSIGNED | LOC_STATE_VALID;
    s->loc_sts = 0x81u;
    s->ctrl_sts = 0x1u; /* ready (tpmSts=1), not idle, no error */
    s->cmd_addr = pa + R_CRB_DATA_BUFFER;
    s->rsp_addr = pa + R_CRB_DATA_BUFFER;

    if (hv_machine_add_mmio(m, pa, 0x1000, s, tpm_read_cb, tpm_write_cb, "tpm-crb") != 0) {
        free(s);
        return NULL;
    }
    return s;
}
