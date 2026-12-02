# 纯手机模式（Phone-Only）

目标：**从拿到 IPA 到进入 Windows 桌面，全程只用 iPhone，不碰电脑。**

原项目（upstream）的三处电脑依赖，逐条拆掉：

| 环节 | 原做法 | 现在 |
|---|---|---|
| 编译出 App | Mac + Xcode + xcodegen + 依赖 | GitHub Actions 上的 macOS runner 出 **未签名 IPA**，手机端签名工具装 |
| 装 App | `xcrun devicectl` 推包 | TrollStore / Esign / SignTools 自签 |
| 开 JIT | Mac 上 `lldb` attach，跑 `_lldb_txm_jit.py` | App 内一键拉起 **StikDebug / StikJIT**（`stikjit://enable-jit` + 内置 `henge-jit.js`） |
| 置备磁盘 | Mac 上跑 `provision_windows_arm64.py`（wimlib + DISM + WinPE） | 两条路：**导入已置备镜像**（今天可用）／**机内解析 ISO 自建**（需编译进 wimlib，见第 4 节） |

## 1. 装 App

1. 在电脑/其他设备上打开本仓库的 Actions → `Build unsigned IPA` → 下载产物 `WindowsiOS-unsigned.ipa`。
   （没有电脑也行：用手机浏览器打开 Actions 页面，登录 GitHub，直接下载 artifact 会得到 zip，用「文件」App 解开即可。）
2. 手机上用 **TrollStore**（最佳，iOS 14–16.6.1 / 17.0 部分版本）或 **Esign / SignTools** 安装这个 IPA。
3. 设置 → 隐私与安全性 → **开发者模式** 打开，重启。
4. 装上 **StikDebug**（或 StikJIT / hange 一类），首次使用需要一次性配对文件，配对后就能在机内 attach 任意 App。

> JIT 这条路绕不开：iOS 26/27 的 TXM 只允许「被调试」的进程持有可执行内存。手机上的 StikDebug 起的就是原来 Mac 上 lldb 的作用，而且它比 lldb 多一个好处——attach 后进程同时获得 jetsam 豁免，所以 3~4.5GB 的客户机内存不用再靠电脑「预留」。

## 2. 装系统：两条路

### A. 导入已置备镜像（今天就能用）

需要三个文件，放进 `Documents/Machines/Win11`：

```
code.fd              64MB   EDK2 ArmVirtQemu AARCH64 固件
vars.fd              64MB   NVRAM（App 可一键生成）
windows11.hvsparse   ~10GB  已置备的 Windows 11 ARM64 系统盘（HVSPARSE 稀疏包）
```

获取方式三选一：

- **「文件」App 拖入**：设置里已开 `UIFileSharingEnabled`，插上 USB 或用 iCloud Drive 把三个文件放进 `Windows 11/Machines/Win11`。
- **App 内「从链接下载」**：给三个文件各填一个直链（自建 OSS/S3/Cloudflare R2 都行），App 流式下载并校验（`code.fd` 查 MZ 头，磁盘查 `HVSPARSE` magic）。
- **AirDrop**：从别的 Apple 设备直接空投到本 App。

文件齐了，进 App → 右下角文件夹图标 → 第 1 步点「启用」→ 回 App 自动 attach → 第 3 步「启动 Windows」。

### B. 机内自建（需要带依赖编译，见第 4 节）

给一个官方 Windows 11 ARM64 ISO，App 自己解、自己改 `boot.wim`、自己建 installer 盘，然后 WinPE 在模拟器里跑 `diskpart` + `dism` + `bcdboot` 把系统落到主盘。等价于电脑端那个 Python 脚本，只是执行者换成了手机。

## 3. 代码改了什么

新增：

- `ios/Sources/DeviceSetup.swift` — 设备端文件管理：目录、导入、下载、校验、生成 NVRAM、空间检查。
- `ios/Sources/DeviceSetupView.swift` — 三步向导 UI（JIT / 文件 / 启动），带文件选择器与链接下载。
- `ios/Sources/Provision/OnDeviceProvisioner.swift` — 机内 ISO 置备流水线（默认编译关闭，见第 4 节）。
- `.github/workflows/build-ipa.yml` — 无签名 IPA 的云端构建。

改动：

- `VMViewModel` — 新增 `showSetup` / `setupReady`；`startJITPoller()` 每 1.5s 轮询「调试器挂上了没 / JIT 能不能拿 / 文件齐了没」，齐了自动起 VM；首次进前台自动拉起 StikDebug 一次。
- `SessionView` — 主界面加「装机向导」入口，文件不全时首次启动直接弹向导。
- `project.yml` — 去掉写死的 `DEVELOPMENT_TEAM` / 描述文件 / 签名身份，改成任何人都能 `CODE_SIGNING_ALLOWED=NO` 出包；资源目录整体打包（方便塞 `vars-template.fd`）。

没有改动的：`core/` `devices/` `host/` 一行没动。JIT、MMU、虚拟硬件全部沿用上游，这是这个项目最值钱的部分，不该为了「纯手机」去动它。

## 4. 机内自建要知道的三件事

**（1）三个库要交叉编译进 App。**

```bash
# libarchive：读 ISO9660 / UDF，Win11 ISO 是 UDF bridge
./configure --host=arm64-apple-ios17.0 --disable-shared --enable-static \
            --without-openssl --without-xml2 --without-expat --without-lz4 --without-zstd
# wimlib：改 boot.wim（startnet.cmd / unattend）
cmake -DCMAKE_TOOLCHAIN_FILE=ios.toolchain.cmake -DPLATFORM=OS64 \
      -DENABLE_SHARED=OFF -DWITH_NTFS_3G=OFF -DWITH_FUSE=OFF
```

然后把两个 `.a` 加进 `project.yml` 的 `LIBRARY_SEARCH_PATHS` / `OTHER_LDFLAGS`，并在 `settings.base` 里加 `GCC_PREPROCESSOR_DEFINITIONS: WINIOS_HAVE_WIMLIB=1`。开关一开，向导里的「从 ISO 自建」才会从灰变亮。

**（2）分区表得自己写。** installer 盘是这个结构（和电脑端 `installer_v4.img` 一致）：

```
GPT
├── p1  ESP      200MB  FAT32   EFI/BOOT/BOOTAA64.EFI、sources/boot.wim
└── p2  DATA     6GB   ExFAT   sources/install.wim
```

FAT32 自己写不复杂（BPB + FAT 表 + 目录项，2GB 以下文件够用）。ExFAT 选它是因为 **WinPE 自带 exfat.sys**，能直接读，而 EFI 不需要读这个分区。NTFS 要拖 ntfs-3g，收益不大。

**（3）首启必须让 UEFI 从第二块盘启动。** `vars.fd` 里塞一条指向 `NVMe#1` 的 `Boot####` 并把 `BootOrder` 置顶，装机完成后 WinPE 会 `bcdboot` 往主盘写引导，下一轮把 `BootOrder` 改回主盘即可——这一步做成 App 里的「切回主盘启动」按钮，别做自动，避免装到一半循环。

## 5. 已知边界

- **首次装机 40–70 分钟**，屏幕别锁（App 已 `isIdleTimerDisabled`），切后台超过 30s 会被系统挂起。
- **内存**：客户机 RAM 取 `os_proc_available_memory()` 与机型物理内存的较小档位（4608 / 4096 / 3584 / 3072 / 2560 / 2048 MiB），JIT 区 384MiB。12GB 的 Duo 能跑 4.5GB，8GB 的 Pro 大概 3GB。
- **JIT 工具跨版本易碎**：StikDebug 依赖具体 iOS 的调试接口，系统升级可能失效，失效时 App 只显示「Waiting for debugger」，VM 不会启动也不会崩。
- **镜像授权**：仓库不附带任何 Windows 镜像。自己买授权、自己下载 ISO。
