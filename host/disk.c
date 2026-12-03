#include <fcntl.h>
#include "../core/machine.h"
#include "disk.h"
#include "iocache.h"

#include <fcntl.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

/* ------------------------------------------------------------------ */
/* Host block write-back/read cache wiring.
 *
 * The cache sits above the raw fd and below the NVMe / virtio-blk device
 * layer: every guest read and write reaches it through hv_disk_read/write, so
 * one consistent view is shared. hvsparse.c is an offline pack/unpack tool,
 * not a runtime layer between the device and the fd, so the cache must not be
 * inserted below it.
 *
 * Disabled by default. HV_DISK_CACHE unset/0 keeps today's passthrough: every
 * request goes straight to pread/pwrite. HV_DISK_CACHE=1 enables the default
 * 24-slot / 64 KiB cache; HV_DISK_CACHE=<MB> sizes the cache to that many
 * mebibytes (slots = MiB / 64 KiB). Read-only images never get a cache.
 */

static int disk_cache_rd(void *opaque, uint64_t off, void *buf, uint64_t len) {
    HvDisk *d = opaque;
    uint8_t *p = buf;
    while (len) {
        ssize_t n = pread(d->fd, p, len, (off_t)(d->offset + off));
        if (n <= 0) return -1;
        p += n;
        off += (uint64_t)n;
        len -= (uint64_t)n;
    }
    return 0;
}

static int disk_cache_wr(void *opaque, uint64_t off, const void *buf, uint64_t len) {
    HvDisk *d = opaque;
    const uint8_t *p = buf;
    while (len) {
        ssize_t n = pwrite(d->fd, p, len, (off_t)(d->offset + off));
        if (n <= 0) return -1;
        p += n;
        off += (uint64_t)n;
        len -= (uint64_t)n;
    }
    return 0;
}

/* Resolve HV_DISK_CACHE. Returns 0 when disabled; on enable writes the slot
 * count to *slots_out. */
static int disk_cache_config(uint32_t *slots_out) {
    const char *e = getenv("HV_DISK_CACHE");
    if (!e || !*e) return 0;
    long v = atol(e);
    if (v <= 0) return 0;
    if (v == 1) {
        *slots_out = IOCACHE_DEFAULT_SLOTS;
        return 1;
    }
    uint64_t bytes = (uint64_t)v * 1024ull * 1024ull;
    uint32_t slots = (uint32_t)(bytes / IOCACHE_DEFAULT_BLOCK);
    if (slots < 1) slots = 1;
    *slots_out = slots;
    return 1;
}

int hv_disk_open(HvDisk *d, const char *path, uint64_t offset, int readonly) {
    d->fd = open(path, readonly ? O_RDONLY : O_RDWR);
    if (d->fd < 0) return -1;
    struct stat st;
    if (fstat(d->fd, &st) != 0 || (uint64_t)st.st_size < offset) {
        close(d->fd);
        return -1;
    }
    d->offset = offset;
    d->size = (uint64_t)st.st_size - offset;
    d->readonly = readonly;
    d->cache = NULL;

    if (!readonly) {
        uint32_t slots = 0;
        if (disk_cache_config(&slots)) {
            d->cache = iocache_create(slots, IOCACHE_DEFAULT_BLOCK,
                                      disk_cache_rd, disk_cache_wr, d);
        }
    }
    return 0;
}

void hv_disk_close(HvDisk *d) {
    if (d->cache) {
        /* Flush dirty blocks before the image goes away; then free the cache. */
        iocache_flush_all(d->cache);
        iocache_destroy(d->cache);
        d->cache = NULL;
    }
    if (d->fd >= 0) close(d->fd);
    d->fd = -1;
}

int hv_disk_read(HvDisk *d, uint64_t off, void *buf, uint64_t len) {
    if (off > d->size || len > d->size - off) return -1;
    if (d->cache) return iocache_read(d->cache, off, buf, len);

    uint8_t *p = buf;
    while (len) {
        ssize_t n = pread(d->fd, p, len, (off_t)(d->offset + off));
        if (n <= 0) return -1;
        p += n;
        off += (uint64_t)n;
        len -= (uint64_t)n;
    }
    return 0;
}

int hv_disk_write(HvDisk *d, uint64_t off, const void *buf, uint64_t len) {
    if (d->readonly || off > d->size || len > d->size - off) return -1;
    if (d->cache) return iocache_write(d->cache, off, buf, len);

    const uint8_t *p = buf;
    while (len) {
        ssize_t n = pwrite(d->fd, p, len, (off_t)(d->offset + off));
        if (n <= 0) return -1;
        p += n;
        off += (uint64_t)n;
        len -= (uint64_t)n;
    }
    return 0;
}

/* HV_FLUSH: 0 fsync; 1 nothing here, what was written is safe in the host's cache as long as the
   host runs; 2 fcntl(F_BARRIERFSYNC). With the write-back cache on, the guest FLUSH first drains
   dirty blocks through flush_all, then the existing knob policy runs on the host fd. */
int hv_disk_flush(HvDisk *d) {
    if (d->readonly) return 0;
    int rc = 0;
    if (d->cache) rc = iocache_flush_all(d->cache);
    switch (hv_knob[HV_K_FLUSH]) {
    case 1: return rc;
    case 2: return fcntl(d->fd, F_BARRIERFSYNC) == -1 ? -1 : rc;
    default: return fsync(d->fd) == -1 ? -1 : rc;
    }
}

int hv_disk_sync(HvDisk *d) {
    if (d->fd < 0 || d->readonly) return 0;
    if (d->cache) {
        if (iocache_flush_all(d->cache) != 0) return -1;
    }
    return fsync(d->fd);
}

void hv_disk_cache_stats(HvDisk *d, void *out) {
    if (!d || !out || !d->cache) return;
    iocache_stats(d->cache, out);
}
