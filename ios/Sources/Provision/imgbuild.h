/* SPDX-License-Identifier: GPL-2.0-or-later */
/*
 * imgbuild.h —— 在手机上直接造一块可被 UEFI / WinPE 读的安装介质。
 *
 * 只做三件事：
 *   1. 写 GPT（保护 MBR + 主/备头 + 128 项分区表，CRC 全算）
 *   2. 在分区里建 FAT32（BPB / FSInfo / 双 FAT / 长文件名）
 *   3. 往里塞文件（流式，支持 >4GB 卷、单文件 <4GiB）
 *
 * 不做：ExFAT / NTFS / 多分区。install.wim 用 wimlib 拆成
 * install.swm + install2.swm 之后，FAT32 的 4GiB 单文件上限就不再是问题。
 */
#ifndef WINIOS_IMGBUILD_H
#define WINIOS_IMGBUILD_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* 进度回调：done/total 是「当前文件」的字节数 */
typedef void (*winimg_progress_cb)(uint64_t done, uint64_t total, void *opaque);

/* 创建镜像并建好 GPT + FAT32。total_bytes 建议 8~12GiB。
 * 成功返回 0；失败返回负的 errno，err 里是可读原因。 */
int winimg_create(const char *path, uint64_t total_bytes, char *err, size_t errlen);

/* 建一块空白稀疏目标盘（不写任何分区表，留给 Setup/DISM 分区）。
 * ftruncate 打洞，未写的块在 APFS 上保持空洞。成功 0，失败负 errno。 */
int winimg_create_blank(const char *path, uint64_t total_bytes, char *err, size_t errlen);

/* 建目录，vpath 形如 "/sources" 或 "/EFI/BOOT"。重复建不报错。 */
int winimg_mkdir(const char *vpath);

/* 把 src_path 写进 vpath（vpath 必须是完整文件路径）。 */
int winimg_add_file(const char *vpath, const char *src_path,
                    winimg_progress_cb cb, void *opaque);

/* 收尾：刷 FAT、写备份 GPT、fsync。 */
int winimg_close(char *err, size_t errlen);

/* 放弃：关闭句柄但不保证一致性（镜像本身要删就删）。 */
void winimg_abort(void);

/* 剩余可分配字节，用来在装机前挡住「空间不够还硬塞」。 */
uint64_t winimg_free_bytes(void);

/* 分区起点（字节），调试用 */
uint64_t winimg_partition_offset(void);

#ifdef __cplusplus
}
#endif

#endif
