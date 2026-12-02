#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""独立解析 imgbuild 产出的镜像：GPT（含 CRC）+ FAT32（含 LFN）+ 文件逐字节比对。
不依赖任何第三方包，故意用另一套实现，避免「自己验自己」。"""

import hashlib
import os
import struct
import sys
import zlib

IMG = sys.argv[1] if len(sys.argv) > 1 else "/tmp/winimg-test.img"
SRC = sys.argv[2] if len(sys.argv) > 2 else "/tmp/winimg-src"


def main() -> int:
    f = open(IMG, "rb")
    size = os.path.getsize(IMG)

    def rd(off, n):
        f.seek(off)
        return f.read(n)

    # ---- MBR ----
    mbr = rd(0, 512)
    assert mbr[510:512] == b"\x55\xaa", "MBR 签名缺失"
    assert mbr[450] == 0xEE, "保护分区类型不是 0xEE"

    # ---- GPT 主头 ----
    hdr = rd(512, 512)
    assert hdr[:8] == b"EFI PART"
    hsz, hcrc = struct.unpack_from("<II", hdr, 12)[0], struct.unpack_from("<I", hdr, 16)[0]
    assert hsz == 92
    calc = zlib.crc32(hdr[:16] + b"\0\0\0\0" + hdr[20:92]) & 0xFFFFFFFF
    assert calc == hcrc, f"头 CRC 不符 {calc:#x} != {hcrc:#x}"

    cur, back, first_u, last_u = struct.unpack_from("<QQQQ", hdr, 24)
    entries_lba, nent, esz, ecrc = struct.unpack_from("<QIII", hdr, 72)
    assert nent == 128 and esz == 128
    ents = rd(entries_lba * 512, nent * esz)
    assert (zlib.crc32(ents) & 0xFFFFFFFF) == ecrc, "分区表 CRC 不符"

    # ---- GPT 备份 ----
    bh = rd(back * 512, 512)
    assert bh[:8] == b"EFI PART"
    bcur, bback = struct.unpack_from("<QQ", bh, 24)
    bent = struct.unpack_from("<Q", bh, 72)[0]
    assert (bcur, bback, bent) == (back, 1, last_u + 1), (bcur, bback, bent, last_u)

    tguid, pguid = ents[:16], ents[16:32]
    p_first, p_last = struct.unpack_from("<QQ", ents, 32)
    label = ents[56:128].decode("utf-16le").rstrip("\x00")
    assert tguid.hex() == "28732ac11ff8d211ba4b00a0c93ec93b", "不是 ESP 类型 GUID"
    print(f"GPT ok  partition {p_first}..{p_last} ({label})")

    # ---- FAT32 BPB ----
    bs = rd(p_first * 512, 512)
    assert bs[510:512] == b"\x55\xaa"
    bps = struct.unpack_from("<H", bs, 11)[0]
    spc = bs[13]
    rsv = struct.unpack_from("<H", bs, 14)[0]
    nfats = bs[16]
    tot32 = struct.unpack_from("<I", bs, 32)[0]
    fatsz = struct.unpack_from("<I", bs, 36)[0]
    rootclus = struct.unpack_from("<I", bs, 44)[0]
    assert bps == 512 and nfats == 2
    assert bs[82:90].startswith(b"FAT32")
    data_lba = p_first + rsv + nfats * fatsz

    fat1 = rd((p_first + rsv) * 512, fatsz * 512)
    fat2 = rd((p_first + rsv + fatsz) * 512, fatsz * 512)
    assert fat1 == fat2, "两份 FAT 不一致"

    def nxt(c):
        return struct.unpack_from("<I", fat1, c * 4)[0] & 0x0FFFFFFF

    def chain(c):
        seen = 0
        while 2 <= c < 0x0FFFFFF8:
            yield c
            c = nxt(c)
            seen += 1
            assert seen < 4_000_000, "FAT 链成环"

    def read_cluster(c):
        return rd((data_lba + (c - 2) * spc) * 512, spc * 512)

    def read_file(clus, sz):
        out = bytearray()
        for c in chain(clus):
            out += read_cluster(c)
            if len(out) >= sz:
                break
        return bytes(out[:sz])

    # ---- FSInfo ----
    fsi = rd((p_first + 1) * 512, 512)
    assert struct.unpack_from("<I", fsi, 0)[0] == 0x41615252
    assert struct.unpack_from("<I", fsi, 484)[0] == 0x61417272
    assert struct.unpack_from("<I", fsi, 508)[0] == 0xAA550000

    def parse_dir(clus):
        buf = bytearray()
        for c in chain(clus):
            buf += read_cluster(c)
        out, lfn = [], []
        for i in range(0, len(buf), 32):
            e = buf[i:i + 32]
            if e[0] == 0x00:
                break
            if e[0] == 0xE5:
                lfn = []
                continue
            if e[11] == 0x0F:
                lfn.append((e[0] & 0x1F, e[1:11] + e[14:26] + e[28:32]))
                continue
            if lfn:
                raw = b"".join(p for _, p in sorted(lfn))
                name = raw.decode("utf-16le", "ignore").split("\x00")[0]
                lfn = []
            else:
                name = e[0:11].decode("ascii", "replace").rstrip()
            cl = (struct.unpack_from("<H", e, 20)[0] << 16) | struct.unpack_from("<H", e, 26)[0]
            sz = struct.unpack_from("<I", e, 28)[0]
            out.append((name, e[11], cl, sz))
        return out

    files = {}

    def walk(clus, prefix):
        for name, attr, cl, sz in parse_dir(clus):
            p = prefix + "/" + name
            if attr & 0x10:
                walk(cl, p)
            else:
                files[p] = read_file(cl, sz)

    walk(rootclus, "")
    for p in sorted(files):
        print(f"  {p}  {len(files[p])} B  sha={hashlib.sha256(files[p]).hexdigest()[:16]}")

    # ---- 逐文件比对 ----
    problems = 0
    for p, data in files.items():
        cand = os.path.join(SRC, os.path.basename(p))
        if os.path.exists(cand):
            if open(cand, "rb").read() != data:
                print(f"!! 内容不符: {p}")
                problems += 1
        elif not p.lower().endswith(".txt"):
            print(f"!! 找不到源文件: {p}")
            problems += 1

    if problems:
        return 1
    print("\nALL CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
