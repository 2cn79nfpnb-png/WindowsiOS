/* SPDX-License-Identifier: GPL-2.0-or-later */
#import "winios_bridge.h"
#include "winios_jit.h"
#include "winlog.h"

/* 手机端安装介质构建（GPT + FAT32） */
#include "imgbuild.h"

/* ISO 装机链路：libarchive 读 UDF/ISO9660，wimlib 拆分 install.wim */
#if WINIOS_HAVE_WIMLIB
#include <archive.h>
#include <archive_entry.h>
#include <wimlib.h>
#endif
