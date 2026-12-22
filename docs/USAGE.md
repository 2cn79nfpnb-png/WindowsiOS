# WindowsiOS 手机端使用指南

适用范围：直板 iPhone / iPad，无 Mac、无 USB 直通，全程在机内完成导入、置备与启动。
配套产物：未签名 IPA（GitHub Actions `Build unsigned IPA` 出包）、EDK2 AAVMF 固件 `code.fd`、NVRAM 模板 `vars.fd`。

---

## 0. 前置条件

| 项 | 要求 | 说明 |
|---|---|---|
| 设备 | iPhone / iPad，iOS 14 起 | 直板机走 slab 全屏布局；折叠机走 Duo 布局 |
| 签名 | TrollStore（首选）/ Esign / SignTools | 免费 Apple ID 自签证书 7 天过期，最多 3 个 App ID |
| 开发者模式 | 设置 → 隐私与安全性 → 开发者模式，重启 | 不开装不上调试态 App |
| JIT 工具 | **内置** StikJIT 引擎（App 自带 `PlugIns/WinJITHelper.appex`，只需一次性导入配对文件并连上 LocalDevVPN）；或外部 StikDebug / StikJIT | 没有调试器 attach，VM 不会启动（只停在 Waiting for debugger） |
| 磁盘空间 | ≥ 20 GB 空闲 | 安装介质 12 GiB + install 镜像暂存 + 余量；空间不足会在开跑前拦截 |
| 内存档位 | 6GB 封顶 2.5GB 客户机；8GB 封顶 3.5GB；12GB 可到 4.5GB | 低于 3GB 客户机时 vCPU 自动降到 2 |

> 仓库不附带任何 Windows 镜像。ISO / 系统盘需自行获取并持有授权。

## 1. 安装 IPA

1. 从 Actions 页下载产物 `WindowsiOS-unsigned.ipa`（手机浏览器可直接下载，得到 zip 后用「文件」App 解开）。
2. 用 TrollStore / Esign / SignTools 安装。
3. 打开系统「开发者模式」并重启。
4. （推荐）用内置 JIT 引擎：把配对文件（`pairingFile.plist`，可用电脑侧 AFC / `idevice_pair` 生成，或直接拖进 `文件` → 我的 iPhone → Windows 11 → StikJIT/pairingFile.plist）放进 App，连上 LocalDevVPN；然后在装机向导第 1 步点「启用 JIT」。App 会拉起自带助手插件 `WinJITHelper.appex` 自动准备 DDI、attach 本进程并执行 `henge-jit.js`，不需要再装外部 JIT 工具。没导入配对文件或系统低于 iOS 17.4 时自动回落到外部 StikDebug / StikJIT。首次启动也会自动拉起一次 JIT attach。
   - 内置引擎前置条件：iOS 17.4+、安装包保留 `get-task-allow`（本仓库构建默认带）、开发者模式已开、配对文件有效、LocalDevVPN 已连接。

## 2. 两条装机路线

机器目录：`App 沙盒/Documents/Machines/Win11/`，可通过「文件」App → 我的 iPhone → Windows 11 直接拖拽文件进去。

### 路线 A：导入已置备镜像（最稳，今天可用）

需要三个文件：

| 文件名 | 大小 | 作用 | 校验规则 |
|---|---|---|---|
| `code.fd` | 64 MB | EDK2 ArmVirtQemu AARCH64 只读固件 | 1–128 MiB，FD 头（`00 04`）或 PE（MZ）头 |
| `vars.fd` | 64 MB | UEFI NVRAM 变量区 | ≥1 MiB；没有现成文件时 App 可一键生成全零模板 |
| `windows11.hvsparse` | ~10 GB | 已置备的 Windows 11 ARM64 系统盘（HVSPARSE 稀疏包；也接受解包后的 `windows11.img` raw 镜像） | >1 GB，magic `HVSPARSE` |

导入方式三选一：

- **文件 App 拖拽**：USB / iCloud Drive 拖进 `Machines/Win11`。
- **App 内「从链接下载」**：填直链（OSS / S3 / R2 均可），App 流式下载并按上表规则校验。
- **AirDrop**：从其他 Apple 设备空投到本 App。

三个文件齐了 → 装机向导 → 第 1 步启用 JIT → 回 App 自动 attach → 第 3 步「启动 Windows」。

### 路线 B：机内从 ISO 自建（本版已接通并加固）

给一个 Windows 11 ARM64 ISO，App 自己雕刻镜像、拆 swm、自建安装介质，再由 WinPE 在模拟器里分区、DISM 落地、bcdboot 建引导。

**准备 ISO**：优先微软官方零售 / 多版本 ISO。第三方精简版、ESD 固态压缩、被打散的镜像可能解析失败（见第 6 节）。

**操作步骤**：

1. 装机向导 → 「从 Windows ISO 安装」→ 在文件选择器里选 ISO。
   - 首次选择会弹系统权限；授权作用域会一直持有到装机结束，中途不要杀进程。
2. 流水线六步，进度条实时刷新：

   | 步骤 | 做什么 | 失败时的典型报错 |
   |---|---|---|
   | 读取 ISO（空间预飞 + 扫描镜像） | 校验 ISO 大小、检查剩余空间、扫描 `MSWIM` 头 | 「磁盘空间不足」「没扫到任何 WIM/ESD 镜像」 |
   | 识别 boot.wim / install.wim | 按大小 + 分卷号分类；支持 ISO 内已分卷 SWM | 「没识别到 boot.wim」「镜像大小异常」 |
   | 拆 install 镜像为 <4 GiB swm | wimlib 拆成 `install.swm` / `install2.swm`…；失败回滚半成品 | 「拆分 install 镜像失败」「分卷为空」 |
   | 建安装介质 disk1 + 空白系统盘 disk0 | 纯 C 写 GPT + FAT32（`installer.img` 12 GiB）；另建 64 GiB 稀疏空白 `windows11.img` 留给 Setup 分区 | 镜像空间不足 |
   | 写入引导文件、boot.wim、install*.swm、应答文件 | 落 `BOOTAA64.EFI`、`sources/boot.wim`、`sources/install*.swm`、根目录 `Autounattend.xml` | 「找不到 BOOTAA64.EFI」 |
   | 生成首启 vars.fd | 有内置模板才写；否则保留你已导入的 `vars.fd` | 「未内置 vars-template.fd」 |

3. 产物落在 `Machines/Win11/`：

   | 文件 | 说明 |
   |---|---|
   | `installer.img` | 12 GiB 安装介质（disk1，WinPE 引导盘） |
   | `windows11.img` | 64 GiB 空白稀疏系统盘（disk0，Setup 自己分区落地） |
   | `boot.wim` | WinPE 引导镜像，已打进介质 |
   | `install.swm` / `install2.swm`… | 拆分后的 install 分卷，已打进介质 |
   | `Autounattend.xml` | 无人值守应答：EFI 300MB + MSR 16MB + 其余 NTFS，装到磁盘 0，`INDEX=1`；预建本地管理员 `User`（空密码）+ 自动登录，隐藏全部 OOBE 页面 |
   | `vars.fd` | NVRAM（模板或你导入的） |

4. 启动模拟器：桥接层同时挂 disk0（空白系统盘）与 disk1（安装介质），UEFI 引导 WinPE；状态栏显示 `Unattended install: WinPE setting up Windows on system disk`。应答文件自动完成分区、落地镜像、写引导、建账户，中途无需点选。应答文件已显式关闭 DynamicUpdate（`Enable=false` / `WillShowUI=Never` / `InstallUpdates=false`），离线装机时不会卡在「正在检查更新」。

## 3. 装机后的首启与切盘

- 安装介质是 `disk1`，目标系统盘是 `disk0`。WinPE 跑完 `bcdboot` 把引导写回 `disk0` 后，重启应进 Windows 首次准备。
- **自动退役安装介质**：每次启动前桥接层跑只读探针 `winimg_probe_disk()` 检查 `windows11.img`——GPT 里有 NTFS 数据分区、ESP 的 FAT32 里出现后备引导器 `\EFI\BOOT\BOOTAA64.EFI`（bcdboot 收尾阶段才写）、且实际落盘 ≥ 6 GiB，三条全满足才判定「已装好」。此时启动链自动不挂 `installer.img`（状态栏显示 `Running Windows 11 ARM64 from system disk ... - installer detached`），固件回退到系统盘 ESP 引导，不再依赖 NVRAM 里有没有 Windows Boot Manager 项，也不会再落进 WinPE 反复回装。三条任一不满足（空盘、只分了区、装到一半中断）则维持原行为继续挂介质走 WinPE。
- 应答文件已做：跳过密钥页、隐藏 EULA / 联网账户 / 本地账户创建 / OEM 注册 / 无线页面，`ProtectYourPC=3`，时区 `China Standard Time`，预建管理员 `User` 并自动登录一次；正常情况下 OOBE 全程不弹窗。
- 多镜像版本的 ISO：固定装 `INDEX=1`，界面会用橙色提示镜像数量；想装别的版本需换源镜像。
- 已知残留风险：① Win11 安装器校验 TPM2.0 / SecureBoot / 内存（≥4GB）。本模拟器带一个**实验性、可选**的 TPM2 CRB 桩（默认关闭，桥接属性 `experimentalTpm` 或环境变量 `HV_TPM=1` 打开）；它只应答 Startup / SelfTest / GetCapability / GetRandom 这类最小命令，**不是真实 TPM**——无背书密钥、无 NV 存储、无真实 PCR 度量、无 attestation。固件是否枚举该桩、Windows 驱动初始化后是否认它，均未真机验证；被校验卡住时仍需换精简版镜像或电脑端置备。② 装完重启的引导顺序：仓库未内置 `vars-template.fd`，NVRAM 里可能没有持久化的 Windows Boot Manager 项；本版由「已装好即卸介质」兜底（见第 3 节），仍保留 `installer.img` 文件本身不删，探针判定条件不满足时照旧走 WinPE。

## 4. 直板机按键 / 入口速查

| 位置 | 功能 |
|---|---|
| 底部悬浮胶囊 | `Esc` / `Tab` / `Win` / `Ctrl+Alt+Del` / 旋转 / 键盘 |
| 弹出键盘 | 粘滞 `Ctrl` `Alt` `Win`（点一下常亮，再点取消）、单次 `Shift`、方向键、`Del` |
| 旋转按钮 | 走场景方向控制；系统方向锁打开时也能转 |
| 触摸屏 | 屏幕直接当触控板 / 触摸板点击；不启用折叠机那套玻璃触控板 |

## 5. 运行中的注意事项

- 首次装机 20–70 分钟：App 已禁用锁屏，但切后台超过约 30 秒会被系统挂起，全程留在前台。
- JIT 工具跨版本易碎：系统升级后调试接口可能失效，App 只显示 Waiting for debugger，VM 不会启动也不会崩；换对应版本的 JIT 工具或等工具更新。
- 3D 加速不可用：Windows 客户机在 iOS 上跑不了 WDDM 驱动（需 EV 签名），仅有 virtio-gpu 2D；别指望跑 3D 游戏或桌面合成特效。
- 客户机内存受 `os_proc_available_memory()` 与机型物理内存双重约束，档位 4608 / 4096 / 3584 / 3072 / 2560 / 2048 / 1536 MiB，JIT 区 384 MiB。

## 6. 故障排查表

> **日志目录**：`Documents/LOG`（「文件」App → 我的 iPhone → Windows 11 → LOG），包含 `app.log`（运行日志 + stdout/stderr + fatalError 文本）、`crash-*.txt`（信号崩溃：signal/si_addr/PC/LR/寄存器/backtrace/slide）、`exception-*.txt`（ObjC 异常）。遇到闪退或报错，把整个 LOG 文件夹发回即可定位。

| 报错 / 现象 | 原因 | 处理 |
|---|---|---|
| `don't have permission to view it` | 文件选择器安全作用域被提前释放（旧版 bug，本版已修） | 确认装的是最新 IPA；重装后重新选 ISO |
| 「ISO 内没扫到任何 WIM/ESD 镜像（MSWIM 头）」 | 非标准 ISO：第三方重打包、改了容器、镜像被打散，或纯数据光盘 | 换官方标准 ISO；或走路线 A 导入已置备镜像 |
| 「最大镜像只有 N MiB，不像 install.wim」 | 分类失败：光盘上 WIM 布局异常 / 有多份小镜像 | 记下候选清单发回排查；换源镜像 |
| 「boot.wim 候选大小异常」 | 次大镜像不是 WinPE（可能是恢复镜像 / 工具镜像） | 换标准 ISO |
| 「拆分 install 镜像失败（错误码 68）」 | 68 = `WIMLIB_ERR_UNSUPPORTED`：源镜像带 solid（ESD 固态压缩，常见于第三方精简 ISO）资源，wimlib 不能直接拆；镜像损坏也会走到这里 | 本版会把 solid 镜像导出重压为标准 LZX WIM 再拆分（在后台线程执行，不再阻塞主线程；耗时较长、需约 20 GB 空闲，`app.log` 里每 10 秒有心跳 `converting solid->LZX` 与内存 `footprint=…MB`）；若仍失败说明镜像损坏或格式异常，换官方 ISO / 电脑端置备后走路线 A |
| 「找不到 BOOTAA64.EFI」 | 引导文件路径与三条候选都不符；错误信息会附 ISO 内条目清单 | 把条目清单发回补路径；确认是 ARM64 UEFI 镜像（不是 x64） |
| 「磁盘空间不足」 | 剩余空间 < 12 GiB 介质 + 余量 | 清理机器目录 / 其他 App 缓存后重试 |
| 分卷为空 / 拆分不完整 | 拆分中途失败，半成品已自动回滚 | 检查 ISO 完整性后重试；仍失败走路线 A |
| 卡在 Waiting for debugger | JIT 引擎未 attach / 配对失效 / 未连 LocalDevVPN | 内置引擎：在向导第 1 步确认「内置引擎 · 配对就绪」，点「启用 JIT」后看下方状态行里的实际报错（DDI 下载、配对文件、端口不可达）；反复失败可点「重置 DDI」或重启设备。外部工具：打开 StikDebug 重新 attach；确认开发者模式已开 |
| WinPE 起来后没自动分区 | 应答文件未被读取 / 镜像索引不符 | 确认介质根目录有 `Autounattend.xml`；多镜像时 INDEX=1 是否对应正确版本 |
| 安装器报 TPM2.0 / SecureBoot / 内存不符合要求 | TPM 桩是实验性最小应答，非真实 TPM；SecureBoot 未实现 | 打开 `experimentalTpm`（`HV_TPM=1`）后重试；仍被拒就换已绕过校验的精简版镜像，或电脑端置备后走路线 A |
| 装完重启又回到 WinPE | 探针未判为「已装好」（通常意味着 bcdboot 没写进 ESP，主盘引导确实缺失），于是仍挂介质引导 | 看状态栏是否出现 `from system disk ... installer detached`；没有则说明系统盘不是可直启状态：重跑一次 WinPE 安装，或关机后手动移除 `installer.img` 排查主盘 |

## 7. 目录与产物对照（`Machines/Win11/`）

```
Machines/Win11/
├── code.fd              # 只读固件（路线 A 导入；路线 B 不生成）
├── vars.fd              # NVRAM（模板或导入）
├── windows11.hvsparse  # 已置备系统盘（路线 A）
├── windows11.img       # 空白稀疏系统盘（路线 B，64 GiB 逻辑容量）
├── installer.img        # 安装介质（路线 B，12 GiB）
├── boot.wim             # WinPE 镜像（临时，已打进介质）
├── install.swm          # install 分卷 1（临时，已打进介质）
├── install2.swm         # install 分卷 2（按需）
└── Autounattend.xml     # 无人值守应答（已打进介质）
```

> 临时件（`boot.wim`、`install*.swm`、`install.wim`、`installer.img`）在流水线成功后会被清理；失败或被系统中断后，下次开始装机也会先自动清理残留，重试前无需手动删。

### 装机日志怎么读（`LOG/app.log`）

- `[PROV]`：流水线步骤（`step N running/done/failed`、`carved …`、拷贝开始/结束）。
- `[IO]`：WIM 搬运进度，每 128 MiB 一行，含 `footprint=…MB avail=…MB`（`avail` 是距 jetsam 上限的剩余可用内存）；拷贝完会打 `verified …`。
- `[HB]`：每 5 秒一条心跳：`progress=…% stage=… mainLag=…ms footprint=…MB avail=…MB`。如果进程被系统静默杀掉且没有 `crash-*.txt`，最后一条 `[HB]` 就是死前内存水位与主线程是否卡住的证据。
- `[WIM]`：拆分 / solid→LZX 重压阶段日志，转换期间每 10 秒一条心跳。
- 装机期间 App 会自动禁止锁屏并申请后台任务断言，但仍建议尽量停留在 App 内不要手动上滑杀掉。
