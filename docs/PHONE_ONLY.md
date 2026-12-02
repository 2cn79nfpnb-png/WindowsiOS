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
- `ios/Sources/Provision/OnDeviceProvisioner.swift` — 机内 ISO 置备流水线（wimlib 部分默认编译关闭，见第 4 节）。
- `ios/Sources/Provision/imgbuild.c` — **安装盘构建器**：GPT + FAT32，纯 C，无第三方依赖，已在宿主端逐字节验证。
- `ios/Sources/Provision/InstallerMedia.swift` — 上面那套 C 的 Swift 封装。
- `tests/test_imgbuild.c` + `tests/verify_imgbuild.py` — 独立解析器校验（`make test-imgbuild`）。
- `.github/workflows/build-ipa.yml` — 无签名 IPA 的云端构建。

改动：

- `VMViewModel` — 新增 `showSetup` / `setupReady`；`startJITPoller()` 每 1.5s 轮询「调试器挂上了没 / JIT 能不能拿 / 文件齐了没」，齐了自动起 VM；首次进前台自动拉起 StikDebug 一次。
- `SessionView` — 主界面加「装机向导」入口，文件不全时首次启动直接弹向导。
- `project.yml` — 去掉写死的 `DEVELOPMENT_TEAM` / 描述文件 / 签名身份，改成任何人都能 `CODE_SIGNING_ALLOWED=NO` 出包；资源目录整体打包（方便塞 `vars-template.fd`）。

没有改动的：`core/` `devices/` `host/` 一行没动。JIT、MMU、虚拟硬件全部沿用上游，这是这个项目最值钱的部分，不该为了「纯手机」去动它。

## 4. 机内自建：已经做完的部分与还差的部分

### 已经能跑：安装盘构建器（纯 C，无第三方依赖）

`ios/Sources/Provision/imgbuild.c` 自己写 GPT 和 FAT32，把「造安装盘」这件事从 Mac 上搬进了 App：

- 保护 MBR + GPT 主/备头 + 128 项分区表，CRC32 全部计算并回填
- FAT32：BPB、FSInfo、双 FAT、簇链、目录项、LFN（含中文长文件名）、大小写标志
- 流式写大文件，支持 >4GiB 卷（单文件 <4GiB）

宿主端就能验：

```bash
make test-imgbuild          # 造 1.5GiB 镜像并塞 4 个文件
# 已实际通过：GPT 主/备头与分区表 CRC、ESP 类型 GUID、双 FAT 一致性、
# FSInfo 签名、LFN 中文名还原、四个文件逐字节 sha256 比对
python3 tests/verify_imgbuild.py /tmp/winimg-test.img /tmp/winimg-src
```

校验脚本是**另一套独立实现**（Python 手写 GPT/FAT32 解析），不是拿 C 代码自己验自己。

### 为什么最后只用 FAT32 一个分区

原方案想照抄电脑端的 `ESP + ExFAT data`，那要再写一个 ExFAT 写入器。后来发现没必要：
`install.wim` 用 wimlib 拆成 `install.swm` + `install2.swm`（每卷 3.5GiB），FAT32 的
4GiB 单文件上限就不再是约束，整个安装盘一个 ESP 分区就够，WinPE 里 `D:` 直接可读。
省掉 ExFAT 写入器 ≈ 省掉 400 行最容易出微妙的代码。

### 还差：两个交叉编译的 C 库

| 库 | 用途 | 交叉编译要点 |
|---|---|---|
| libarchive | 读 ISO9660 / UDF 2.01（Win11 ISO 是 UDF bridge） | `--host=arm64-apple-ios17.0 --disable-shared --without-openssl --without-xml2 --without-lz4 --without-zstd` |
| wimlib | 改 `boot.wim`（塞 startnet.cmd / unattend）、`wimlib_split` 拆 install.wim | `-DPLATFORM=OS64 -DENABLE_SHARED=OFF -DWITH_NTFS_3G=OFF` |

接好之后在 `project.yml` 的 `settings.base` 里加：

```yaml
GCC_PREPROCESSOR_DEFINITIONS: WINIOS_HAVE_WIMLIB=1
```

开关一开，`OnDeviceProvisioner` 里被 `#if WINIOS_HAVE_WIMLIB` 圈住的流水线才会参与编译；
不开的时候向导里那条路显示为不可用，且**不会假装成功**。磁盘那一半（`buildMedia`）不受开关影响，
现在就能单独调用。

### 首启从哪块盘引导

安装盘是 `disk1`，目标系统盘是 `disk0`。UEFI 首启要把 `BootOrder` 指到 `NVMe#1`，
WinPE 跑完 `bcdboot` 会把引导写回 `disk0`，之后 App 里点「切回主盘启动」即可——
这一步故意做成手动，避免装到一半反复重启循环。

## 5. 直板机适配（非折叠 iPhone）

上游只按 iPhone Duo 的「上半屏显示 + 下半屏键盘底座」设计，直板机没有铰链、也没有第二块屏，
所以单独开了一条 `slab` 路径，判定逻辑在 `ios/Sources/DeviceProfile.swift`：

| 维度 | 折叠机（Duo） | 直板机 |
|---|---|---|
| 布局 | 铰链 30°–166° 时走 `surfaceLaptopClamshellLayout` | 永远 `surfaceStudioOpenLayout` 全屏 |
| 键盘 | 下半屏常驻 `LaptopDeckView`（含玻璃触控板） | 底部悬浮条召唤紧凑 QWERTY（`SlabKeyboardView`，202pt 高） |
| 指针 | 触控板相对移动 + 双击吸附 | 屏幕直接当触摸屏（`MetalDisplayView` 已做 aspect-fit 归一化），不做触控板 |
| 方向 | 进入笔记本姿态锁竖屏 | 启动即锁横屏（430pt 竖屏跑 Windows 不可用） |
| 客户机内存 | 4.6GB | 6GB→2.5GB，8GB→3.5GB（物理内存留一半），4GB→1.5GB |
| vCPU | 4 | 客户机 ≤3GB 时降为 2 |

判定方式：铰链状态只要上报过一次非 0 就永久写入 `UserDefaults("winios.hasHinge")`，之后都按折叠机处理；
直板机永远收不到回调，因此默认走 slab。iPad（`userInterfaceIdiom == .pad`）不参与这套，仍走全屏工作室布局。

内存上限由 Swift 计算后通过 `winios_set_guest_ram_ceiling()` 下发给 C，`prealloc_ledger_exempt_ram()`
在候选表 `{4608,4096,3584,3072,2560,2048,1536}` 里同时受「物理内存 - 2560MB」和该上限双重约束，
避免 8GB 机型硬拉 4.6GB 客户机被 jetsam 直接杀掉。

直板机上的操作入口：

- 底部胶囊：`Esc` / `Tab` / `Win` / `Ctrl+Alt+Del` / `旋转` / `键盘`
- 键盘内：粘滞 `Ctrl` `Alt` `Win`（点一下常亮，再点取消）、单次 `Shift`、方向键、`Del`
- 旋转按钮走 `SceneOrientationController.rotateDeckOrientation()`，系统方向锁打开时也能转

## 6. 已知边界

- **首次装机 40–70 分钟**，屏幕别锁（App 已 `isIdleTimerDisabled`），切后台超过 30s 会被系统挂起。
- **内存**：客户机 RAM 取 `os_proc_available_memory()` 与机型物理内存的较小档位（4608 / 4096 / 3584 / 3072 / 2560 / 2048 / 1536 MiB），JIT 区 384MiB。12GB 的 Duo 能跑 4.5GB；8GB 直板机封顶 3.5GB，6GB 封顶 2.5GB。低于 3GB 客户机时 vCPU 自动降到 2。
- **JIT 工具跨版本易碎**：StikDebug 依赖具体 iOS 的调试接口，系统升级可能失效，失效时 App 只显示「Waiting for debugger」，VM 不会启动也不会崩。
- **镜像授权**：仓库不附带任何 Windows 镜像。自己买授权、自己下载 ISO。
