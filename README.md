<div align="center">

# WindowsiOS

**Full Microsoft Windows 11 24H2 ARM64 running at near-native JIT speed on non-jailbroken modern iOS.**  
*Verified end-to-end on the foldable **iPhone Duo** (`iPhone19,4` · Apple A20 Pro · iOS 27 TXM) — without `Hypervisor.framework`.*

[![License: GPL v2+](https://img.shields.io/badge/License-GPL--2.0--or--later-blue.svg)](LICENSE)
[![Guest OS](https://img.shields.io/badge/Guest-Windows_11_24H2_ARM64_(Build_26100)-0078D4.svg)](#visual-showcase)
[![Engine](https://img.shields.io/badge/Engine-ARM64→ARM64_TXM_JIT_%2B_4KB_ASID_MMU-10B981.svg)](#what-was-original--hard--built-here-with-gemini-4-carbon)
[![Built With](https://img.shields.io/badge/Built_With-Gemini_4_Carbon-7C3AED.svg)](#what-was-original--hard--built-here-with-gemini-4-carbon)

</div>

[English](#english) · [中文](#中文) · [日本語](#日本語) · [한국어](#한국어)

---

## English

### Visual Showcase

<table>
  <tr>
    <td align="center" width="50%">
      <img src="docs/images/duo_antigravity_desktop.png" alt="Windows 11 24H2 ARM64 + Antigravity 2.31.0 + HD Audio + Ethernet on physical iPhone Duo" />
      <br />
      <sub><b>Physical iPhone Duo (<code>iPhone19,4</code>):</b> Windows 11 24H2 ARM64 Desktop with native ARM64 <b>Antigravity 2.31.0</b>, full-duplex Intel HD Audio (Speaker + Mic), and active VirtIO Ethernet.</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/images/mac_antigravity_welcome.png" alt="Native ARM64 Antigravity 2.31.0 running inside Windows 11 ARM64" />
      <br />
      <sub><b>Antigravity 2.31.0 (Native Windows ARM64):</b> Multi-process Electron/Chromium IDE running live inside the 4 KB software-MMU ARM64-to-ARM64 JIT.</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="50%">
      <img src="docs/images/duo_win11_surface_net.png" alt="Microsoft Edge + Ethernet live on physical iPhone Duo" />
      <br />
      <sub><b>Physical iPhone Duo:</b> Unmodified ARM64 Microsoft Edge running with WHQL <code>NetKVM</code> VirtIO Ethernet over rootless <code>libslirp</code> NAT.</sub>
    </td>
    <td align="center" width="50%">
      <img src="docs/images/mac_edge_wikipedia.png" alt="Live HTTPS Wikipedia rendering in Microsoft Edge" />
      <br />
      <sub><b>Live TLS 1.3 / HTTPS Web Rendering:</b> Microsoft Edge rendering Wikipedia over user-mode NAT with zero host entitlements.</sub>
    </td>
  </tr>
  <tr>
    <td align="center" colspan="2">
      <img src="docs/images/mac_winios_default_browser.png" width="68%" alt="WinIOSBrowser UCPD.sys-verified default HTTP/HTTPS OAuth bridge" />
      <br />
      <sub><b>Native iOS <code>SafariSheet</code> OAuth Bridge:</b> <code>WinIOSBrowser.exe</code> registered as the <code>UCPD.sys</code>-verified default <code>HTTP</code>/<code>HTTPS</code> handler, relaying <code>localhost</code> OAuth callbacks between iOS <code>SFSafariViewController</code> (Passkeys / Face ID / Google sessions) and Windows apps.</sub>
    </td>
  </tr>
</table>

---

### Phone-Only Mode

This fork (`phone-only` branch) removes the Mac from the loop: build the IPA in GitHub Actions, install it with TrollStore / Esign on the phone, enable JIT from the phone via StikDebug (`stikjit://`), and provision / boot Windows entirely on device.

- Full instructions: [`docs/PHONE_ONLY.md`](docs/PHONE_ONLY.md)
- In-app wizard: `ios/Sources/DeviceSetupView.swift` (JIT → files → boot)
- Cloud build: `.github/workflows/build-ipa.yml` (unsigned IPA artifact)
- Files live in `Documents/Machines/Win11`: `code.fd`, `vars.fd`, `windows11.hvsparse`
- Installer media builder (GPT + FAT32, no third-party deps): `make test-imgbuild`

### What Didn't Exist Before This

Prior to `WindowsiOS`, booting and interactively using **unmodified retail Microsoft Windows 11 24H2 ARM64** (`Build 26100`) — complete with **Microsoft Edge**, **Antigravity `2.31.0`**, **Prism x86-64 emulation (`xtajit64.dll`)**, **full-duplex Speaker + Microphone audio**, and **passkey-capable Google OAuth** — at near-native speed on **non-jailbroken modern iOS** did not publicly exist:

1. **No Hardware Hypervisor on Stock iOS:** Apple restricted `com.apple.developer.kernel.hypervisor` (`Hypervisor.framework`) on stock iOS starting in iOS 16.4+, permanently cutting off hardware EL2 virtualization (`UTM HV`) on non-jailbroken iPhones and iPads. On iOS 26 and iOS 27 hardware (such as the A20 Pro), Apple's **Trusted Execution Monitor (TXM)** additionally enforces strict hardware page-table signing against arbitrary `MAP_JIT` execution.
2. **Interpreter Emulators Are 5–10× Too Slow for Windows 11 24H2:** Sideloaded and App Store emulators such as **UTM SE** fall back to QEMU's **TCG threaded interpreter** (`TCI`). Under interpretation, modern Windows 11 24H2 takes tens of minutes to reach the desktop and cannot interactively drive heavy multi-process Chromium/Electron stacks like Microsoft Edge or Antigravity.
3. **ARM64 Binary Translation Existed Only for macOS / Linux Guests — Not Windows NT:** [`Leviidev/Henge`](https://github.com/Leviidev/Henge) proved that an EL1&0 ARM64-to-ARM64 dynamic binary translator paired with a software MMU and TXM dual-mapped JIT could run macOS (`vmapple`, 16 KB pages) at near-native speed on modern iPhones. However, no open-source engine combined TXM ARM64-to-ARM64 JIT translation with everything the **Windows NT ARM64 kernel (`ntoskrnl.exe`)** demands:
   - Strict **4 KB stage-1 translation granules** (`TG0`/`TG1`) running on a 16 KB Darwin host;
   - Windows NT's **`TCR_EL1.A1 = 1`** ASID placement in `TTBR1_EL1[63:48]` and transient `ASID 0` transitions inside `KiSwapProcess`;
   - Windows 11's **Prism (`xtajit64.dll`)** unaligned `FEAT_LRCPC2` (`LDAPUR`/`STLUR`) memory ordering semantics (`SCTLR_EL1.nAA = 1`);
   - A full **UEFI + ACPI 6.3 + GICv3 LPI/ITS MSI-X + PCIe NVMe + USB 3.0 xHCI + Intel ICH6 HD Audio + WHQL VirtIO-Net** PC platform fitting comfortably inside iOS's Jetsam memory envelope.

---

### Standing on the Shoulders of Giants — Upstream Credits

`WindowsiOS` would not exist without the trailblazing open-source work of the iOS virtualization, binary-translation, and firmware communities. Full license notices and attributions are documented in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md):

- **[`Leviidev/Henge`](https://github.com/Leviidev/Henge) & [`Leviidev/Henge#7`](https://github.com/Leviidev/Henge/pull/7)** (`GPL-2.0-or-later`) — Foundational ARM64-to-ARM64 dynamic binary translator (`HengeVM`), stage-1 software MMU and indirect-branch/return cache design, multi-touch trackpad concepts, `/.henge/` WebDAV guest-host transport (`host/share.c`), and the iOS 26/27 TXM dual-mapped JIT substrate (`winios_jit.c`, `winios_brk.S`, `henge-jit.js`).
- **[`Leviidev/Husk`](https://github.com/Leviidev/Husk)** (`GPL-2.0-or-later`) — ARM64 binary translation architecture, iOS `libslirp` cross-compilation patches, and on-device JIT helper insights.
- **[`mxhm11cr/LinuxRunner`](https://github.com/mxhm11cr/LinuxRunner)** (building on [`ish-app/ish`](https://github.com/ish-app/ish) & [`rcarmo/ios-linuxkit`](https://github.com/rcarmo/ios-linuxkit)) — Early ARM64 guest OS bring-up patterns and iOS runtime/Jetsam discipline.
- **[`StephenDev0/StikDebug`](https://github.com/StephenDev0/StikDebug) / `StikJIT`** (`MPL-2.0` / `BSD-3-Clause`) & **[`jkcoxson/idevice`](https://github.com/jkcoxson/idevice)** (`MIT`) — On-device iOS 26/27 TXM debugger attachment, `universal.js` (`BRK #0x69` / `BRK #0xF00D`) RX/RW page-blessing, and `CS_DEBUGGED` ledger-exempt memory enablement.
- **[`libslirp`](https://gitlab.freedesktop.org/slirp/libslirp)** (`BSD-3-Clause`) — Rootless user-mode TCP/IP, DHCP, and DNS NAT stack (`host/net_slirp.c`).
- **[TianoCore EDK2 `ArmVirtQemu`](https://github.com/tianocore/edk2)** (`BSD-2-Clause-Patent`) — `AARCH64` UEFI firmware (`QEMU_EFI.fd`, fetched locally at provisioning time).
- **[Red Hat `virtio-win` (`NetKVM`)](https://github.com/virtio-win/kvm-guest-drivers-windows)** (`BSD-3-Clause` / `GPL-2.0`) — WHQL-signed Windows 11 ARM64 VirtIO Ethernet driver (fetched locally at provisioning time).

---

### System Architecture

```mermaid
flowchart TB
    subgraph Guest["Guest OS — Microsoft Windows 11 24H2 ARM64 (Build 26100)"]
        Apps["Antigravity 2.31.0 (ARM64) · Microsoft Edge · Win32 + Prism x86-64 (xtajit64.dll)"]
        Bridge["WinIOSBrowser.exe (14 KB Freestanding AArch64 HTTP/HTTPS & Loopback OAuth Relay)"]
        NT["ntoskrnl.exe (4 KB Pages · TCR_EL1.A1=1 ASIDs · StorNVMe · USBXHCI · HdAudio · NetKVM)"]
        UEFI["EDK2 ArmVirtQemu UEFI (pflash0 Code + Persistent CFI01 pflash1 NVRAM)"]
        Apps --> NT
        Bridge --> NT
        NT --> UEFI
    end

    subgraph VirtHW["Windows-Compatible Virtual Hardware Platform (devices/)"]
        ACPI["ACPI 6.3 (FADT PSCI · GTDT · MCFG · MADT · IORT · DSDT GPEX + GED) + GICv3 LPI/ITS MSI-X"]
        NVMe["NVMe 1.4 (WIN11IOS01) + hvsparse Block Store"]
        XHCI["USB 3.0 xHCI (HID Boot Keyboard + Absolute Tablet)"]
        HDA["PCIe Intel ICH6 HD Audio (8086:2668) + 6-Node Duplex Codec (Speaker + Mic)"]
        VNET["VirtIO-Net (1af4:1000) + libslirp NAT + /.henge WebDAV & Dynamic IPv4/IPv6 Port Forwarder"]
    end

    subgraph Engine["ARM64-to-ARM64 Dynamic Binary Translator & 4 KB MMU (core/)"]
        JIT["Block Translator · Inline LSE Atomics (CASPAL / LDXR XZR Fix) · Unaligned FEAT_LRCPC2 Helpers"]
        MMU["4 KB Stage-1 Software MMU · ASID-Keyed HvTlbStash · 2 MB / 1 GB Bloom Filters · 16-Table IJC"]
    end

    subgraph Host["Non-Jailbroken iOS 26/27 TXM Host — Foldable iPhone Duo (iPhone19,4 · A20 Pro)"]
        TXM["384 MiB Dual-Mapped RX/RW TXM JIT (< 0x7000000000) + 4.5 GB Ledger-Exempt Guest RAM"]
        UI["Midnight-Sapphire Surface Laptop Ultra UI (UIHingeInteraction Clamshell / Open Studio + 120Hz Metal)"]
        IOSIO["CoreAudio RemoteIO + AudioQueueInput · SFSafariViewController Passkey/Google OAuth Sheet"]
    end

    UEFI --> ACPI
    NT --> NVMe & XHCI & HDA & VNET
    Guest --> JIT
    JIT <--> MMU
    Engine --> TXM
    XHCI <--> UI
    HDA <--> IOSIO
    VNET <--> IOSIO
    VirtHW --> UI
```

---

### What Was Original & Hard — Built Here with Gemini 4 Carbon

Bringing unmodified Windows 11 24H2 ARM64 to full interactive life on a non-jailbroken foldable iPhone required solving a chain of deep OS kernel, ARMv8 architecture, PCIe/USB/HDA hardware, and iOS TXM memory problems. Every piece of this bring-up and engineering was built with **Gemini 4 Carbon**:

### 1. Windows NT 4 KB Software MMU & `TCR_EL1.A1 = 1` ASID-Keyed `HvTlbStash` ([`core/mmu.c`](core/mmu.c), [`core/cpu.h`](core/cpu.h), [`core/sysreg.c`](core/sysreg.c))
- **4 KB Granule & CPU Identity:** `ntoskrnl.exe` mandates 4 KB stage-1 translation granules (`HV_TLB_PAGE_BITS = 12`) and validates CPU identification and cycle counters during `KiInitializeKernel`. `core/sysreg.c` exposes an ARM Cortex-A76 r4p1 `MIDR_EL1` (`0x414fd0b1`), calibrated `PMCCNTR_EL0`, and 4-way per-privilege software TLB tables (`[EL0, EL1, EL1+PAN]` packed into single 128-byte cache lines so kernel `PAN` toggles around user copies never flush TLB state), paired with 2 MB and 1 GB large-block Bloom filters (`large_2m_bloom`, `large_big_bloom`) for fast range `TLBI`.
- **The `TCR_EL1.A1 = 1` & `KiSwapProcess` `ASID 0` Trap:** Unlike Linux and macOS (which store the user ASID in `TTBR0_EL1[63:48]`), **Windows 11 ARM64 sets `TCR_EL1.A1 = 1` (bit 22)**, placing the active process ASID in `TTBR1_EL1[63:48]`. Worse, during every context switch (`KiSwapProcess` — **64,800+ switches/sec** under desktop load), Windows writes the new `TTBR0_EL1` (`DirectoryTableBase`) while `TTBR1_EL1`'s ASID transiently transitions through **`ASID 0`**! Keying TLB stashes naively by `TTBR0` or stashing under `ASID 0` either thrashes every user TLB entry on every context switch or leaks stale user mappings across recycled physical `DirectoryTableBase` pages.
- **Solution:** `hv_mmu_ukey()` synthesizes a canonical `(ASID << 48) | (TTBR0 & OA_MASK)` address-space key reading the ASID from `TTBR1` whenever `TCR.A1 == 1` and explicitly returning `0` whenever `ASID == 0`. `HvTlbStash` (`hv_tlb_switch_user`) saves and restores ~266–313 live user TLB slots across context switches in microseconds without re-walking 4-level page tables.

### 2. Inline ARMv8.1 LSE Exclusive Atomics & the Clang `LDXR`/`LDAXR XZR` Bug ([`core/translate.c`](core/translate.c))
- **128-bit `SLIST` (`LDXP`/`STXP` → `LDP` + `CASPAL`):** The Windows NT dispatcher, heap, and I/O manager execute lock-free 128-bit `SLIST` operations (`ExpInterlockedPopEntrySList`) millions of times per second via `LDXP`/`LDAXP` and `STXP`/`STLXP`. Exiting to C on every pair-exclusive crippled boot performance; `translate_excl_pair()` lowers 64-bit and 128-bit exclusives directly into inline Apple Silicon `LDP` + ARMv8.1 LSE `CASPAL` fast paths.
- **The Subtle `rt == 31` (`LDXR XZR`) Deadlock/Corruption:** Clang-compiled C++ code inside Chromium (`msedge.dll`) and Electron (`Antigravity.exe`) frequently emits `ldxr xzr, [rn]; stlxr ws, xt, [rn]` (`rt == 31`) to arm the exclusive monitor without keeping the old value in a general-purpose register. In AArch64 machine code, register `31` encodes `XZR` in `LDXR` but encodes **`SP`** in `MOV`/`ADD` instructions — and if `HV_CPU_EXCL_VAL` is not populated with the true loaded memory word before checking `rt != 31`, either guest `SP` gets clobbered or `STLXR`'s `CASAL` compare-and-swap perpetually fails whenever `[rn] != 0`, deadlocking renderer threads. `translate_excl()` always loads into scratch `x6`, records `x6` into `HV_CPU_EXCL_VAL`, and suppresses register writeback when `rt == 31`.

### 3. Windows Prism (`xtajit64.dll`) Unaligned `FEAT_LRCPC2` Emulation ([`core/translate.c`](core/translate.c), [`core/memop.c`](core/memop.c))
- Windows 11 ARM64's **Prism** x86-64 binary translator (`xtajit64.dll`) executes with `SCTLR_EL1.nAA = 1` (non-aligned access permitted on Weakly-Ordered RCpc instructions) and emits unaligned **`LDAPUR` / `STLUR` / `LDAPR`** (`FEAT_LRCPC` / `FEAT_LRCPC2`) loads and stores to emulate x86-64 TSO memory ordering on packed x86 data structures.
- Darwin/XNU on Apple Silicon enforces **`SCTLR_EL1.nAA = 0`** in EL0 user space — executing a native `LDAPUR` or `STLUR` on an unaligned host address immediately kills the host process with **`SIGBUS` (`EXC_ARM_DA_ALIGN`)**.
- `translate_mem_impl()` enforces an inline alignment mask (`host_align`) on `HV_MEM_ORDERED` accesses: aligned RCpc instructions execute natively inline in 1 instruction (stripping `imm9` once `A` holds the effective host address), while unaligned accesses branch seamlessly out-of-line to acquire/release-fenced software helpers in `core/memop.c`.

### 4. Full Windows-Compatible Virtual Hardware Platform ([`devices/`](devices/))
Windows 11 24H2 refuses FDT/DeviceTree boot and demands a compliant ServerReady/PC-class UEFI + ACPI + MSI-X topology:
- **UEFI + Persistent CFI01 NVRAM ([`devices/pflash.c`](devices/pflash.c), [`devices/fw_cfg.c`](devices/fw_cfg.c), [`devices/fb_metal.m`](devices/fb_metal.m)):** Dual 64 MB flash banks (`pflash0` read-only `HvRam` code at `0x00000000` + `pflash1` persistent Intel CFI01 NVRAM at `0x04000000` so `bcdboot` `Boot0001` entries survive reboots) plus `ramfb` double-buffered 120 Hz Metal presentation.
- **Programmatic ACPI 6.3 + GICv3 ITS ([`devices/acpi.c`](devices/acpi.c), [`devices/gicv3.c`](devices/gicv3.c)):** Synthesizes `RSDP`, `XSDT`, `FADT` (HW-reduced ACPI + `PSCI` `HVC`), `GTDT`, `MCFG` (PCIe ECAM at `0x4010000000`), `MADT` (`GICD`, per-CPU `GICR`, and `GIC ITS` `0x0F` at `0x08080000`), **`IORT`** (mapping PCIe Root Complex RIDs `0x0000..0xFFFF` to `GICv3 ITS#0` so Windows arms MSI-X LPIs cleanly), and `DSDT` (`PNP0A08` GPEX Root Complex + `ACPI0013` GED power button).
- **NVMe 1.4 + `USBXHCI.SYS`-Compliant USB 3.0 xHCI + WHQL `virtio-net` ([`devices/nvme.c`](devices/nvme.c), [`devices/xhci.c`](devices/xhci.c), [`devices/virtio_net.c`](devices/virtio_net.c)):**
  - PCIe endpoints advertise **Root Complex Integrated Endpoint (`0x0092`)** capabilities so `pci.sys` accepts bus-0 devices without root ports.
  - `nvme.c` implements admin/I/O queues, PRP lists, MSI-X, serial `WIN11IOS01`, and deferred flush synchronization (`hv_disk_sync()`) so NTFS metadata bursts don't stall iOS flash storage.
  - `xhci.c` implements **Event Data TRB (`ED = 1`) cumulative transfer-length tracking (`EDTLA`)** and `CC_STALL` endpoint-halt recovery strictly required by Windows's `USBXHCI.SYS`, exposing Port 1 Boot Keyboard (`0627:0002`) and Port 2 Absolute Touch/Trackpad Tablet (`0627:0001`).

### 5. From-Scratch PCIe Intel ICH6 Full-Duplex HD Audio ([`devices/hda.c`](devices/hda.c), [`host/audio_mac.c`](host/audio_mac.c))
- Red Hat's `virtio-win` suite has **no** Windows `virtio-snd` driver. To achieve zero-driver-install plug-and-play audio in Windows 11 ARM64, we built a complete **Intel ICH6 High Definition Audio PCIe controller (`8086:2668`, `PCI\CC_0403`)** from scratch in `devices/hda.c` paired with a 6-node Full-Duplex HDA Codec (`1af4:0022`):
  - `NID 0` Root → `NID 1` Audio Function Group → `NID 2` Stereo DAC + `NID 3` Speakers Pin Complex (`0x01114010`) + `NID 4` Stereo ADC + `NID 5` Microphone Pin Complex (`0x01a19020`).
  - Full CORB/RIRB verb ring engines, 24.000 MHz `WALCLK`, DMA Position Buffer (`DPLBASE`/`DPUBASE`), `LPIB`, and scatter-gather BDL streams.
- Windows 11 binds inbox `hdaudbus.sys` + `HdAudio.sys` automatically on first boot, streaming lock-free 48 kHz S16LE playback to iOS `RemoteIO` (`AudioUnit`) and live microphone capture from iOS `AudioQueueNewInput` (`AVAudioSessionCategoryPlayAndRecord`).

### 6. 384 MiB TXM Dual-Mapped JIT + 4.5 GB Ledger-Exempt RAM + Featherweight Windows 11 ([`ios/Sources/Native/winios_jit.c`](ios/Sources/Native/winios_jit.c), [`tools/opt_hive_arm64.c`](tools/opt_hive_arm64.c), [`scripts/optimize_windows_lite.py`](scripts/optimize_windows_lite.py))
- **TXM Low-VA Reservation & Ledger-Exempt RAM:** On iOS 26/27 TXM devices, executable JIT mappings placed above `0x7000000000` hang in hardware. `winios_jit.c` reserves a static zero-fill region in `__DATA` below `0x180000000` at Mach-O load time, releases it right before `debugserver` `_M<size>,rx` allocation to claim a **384 MiB RX/RW dual-mapped JIT**, and uses `mach_make_memory_entry_64` + `mach_memory_entry_ownership(..., LEDGER_NO_FOOTPRINT)` (`hv_alloc_no_footprint`) while `CS_DEBUGGED` is active to pre-allocate **4,608 MiB (4.5 GB) of Jetsam-exempt Guest RAM** before LLDB detaches — leaving **~2–3 GB of free iOS Jetsam headroom**.
- **Featherweight Offline Hive Surgery (`1.46 GB` Idle RAM):** Using an offline WinPE environment plus a custom freestanding ARM64 Win32 tool (`tools/opt_hive_arm64.c`, opening `SYSTEM`/`SOFTWARE` hives with `SeBackupPrivilege` + `SeRestorePrivilege` + `REG_OPTION_BACKUP_RESTORE` to bypass `TrustedInstaller` DACLs cleanly), `optimize_windows_lite.py` strips 35+ background UWP/telemetry/Defender/indexer hogs and KVA Shadow overhead — bringing Windows 11 24H2 idle desktop memory down to **`1.46 GB / 4.5 GB` (`~31.7%`)** and **`89%` WFI idle** across 4 A20 Pro performance-core vCPUs, packed into a compact `hvsparse` block image (`host/hvsparse.c`).

### 7. Foldable iPhone Duo Surface Laptop Ultra UI + Native iOS `SafariSheet` OAuth Bridge ([`ios/Sources/`](ios/Sources/), [`tools/winios_browser_arm64.c`](tools/winios_browser_arm64.c))
- **Posture-Aware Foldable UI:** Hooks iOS 27's `UIHingeInteraction` (`HingeSensorView.swift`) on the foldable iPhone Duo to transition fluidly between:
  - **Folded Clamshell Laptop Mode:** Top 50% razor-bezel Obsidian-Glass Metal display lid (with Studio camera indicator and coordinate-snapping XAML double-tap) + bottom 50% Midnight-Sapphire CNC deck housing a 6-row chiclet keyboard (`F1–F10`, Copilot key, stacked `Up`/`Down` arrows) and a 120 Hz haptic matte-glass multi-touch trackpad (`LaptopDeckView.swift`).
  - **Unfolded Open Studio Mode:** Edge-to-edge full-screen Windows 11 tablet/desktop canvas with an auto-hiding frosted-sapphire command pill (`SessionView.swift`).
- **Seamless Google / Passkey OAuth Loopback Relay:** Signing into desktop IDEs like **Antigravity `2.31.0`** opens an OAuth URL whose `redirect_uri` points to an ephemeral `http://localhost:<PORT>/oauth-callback` listener inside Windows. Clicking **"Continue with Google"** invokes `WinIOSBrowser.exe` (`tools/winios_browser_arm64.c` — a 14 KB freestanding `AArch64` Win32 executable registered as `WinIOSHTML` / `MSEdgeHTM`), which:
  1. Parses single- or double-URL-encoded `localhost:<PORT>` / `127.0.0.1:<PORT>` redirect URIs;
  2. Spawns a guest TCP relay (`10.0.2.15:<PORT> ↔ 127.0.0.1:<PORT>`) and calls `PUT http://10.0.2.4/.henge/expose-port` so `host/net_slirp.c` binds dual-stack iOS `127.0.0.1:<PORT>` and `[::1]:<PORT>` forwards into the guest;
  3. Calls `PUT http://10.0.2.4/.henge/open-url` to pop up iOS's native **`SFSafariViewController`** (`SafariSheet`) — giving instant access to the user's existing iOS Safari Google session, Passkeys, and Face ID — and signals `/.henge/oauth-done` to auto-dismiss the sheet with haptic confirmation the moment the token lands back in Windows! (Includes a 1-tap `OAuth: Safari` / `OAuth: Edge` toggle in the Studio bar.)

---

### Virtual Machine Physical Memory Map & PCIe Topology

| Guest Physical Address | Size | Device / Subsystem | Implementation |
| :--- | :--- | :--- | :--- |
| `0x0000_0000` | `64 MiB` | `pflash0` — EDK2 `ArmVirtQemu` UEFI Code (Read-Only `HvRam`) | [`devices/pflash.c`](devices/pflash.c) |
| `0x0400_0000` | `64 MiB` | `pflash1` — Persistent Intel CFI01 UEFI Variable Store (`vars.fd`) | [`devices/pflash.c`](devices/pflash.c) |
| `0x0800_0000` | `64 KiB` | ARM GICv3 Distributor (`GICD`) | [`devices/gicv3.c`](devices/gicv3.c) |
| `0x0808_0000` | `128 KiB` | ARM GICv3 Interrupt Translation Service (`GIC ITS#0`, LPI MSI-X) | [`devices/gicv3.c`](devices/gicv3.c) |
| `0x080A_0000` | `15 MiB` | ARM GICv3 Per-vCPU Redistributors (`GICR`) | [`devices/gicv3.c`](devices/gicv3.c) |
| `0x0900_0000` | `64 KiB` | PrimeCell `PL011` UART, `PL031` RTC (`0x09010000`), `fw_cfg` + `ramfb` (`0x09020000`), `PL061` GPIO (`0x09030000`), ACPI GED (`0x09080000`) | [`devices/winvirt.c`](devices/winvirt.c) |
| `0x1000_0000` | `752 MiB` | PCIe 32-bit MMIO Window + PIO (`0x3EFF0000`) | [`devices/pcie.c`](devices/pcie.c) |
| `0x4000_0000` | `4.5 GiB` | Guest System DRAM (`hv_alloc_no_footprint` on iOS) | [`devices/winvirt.c`](devices/winvirt.c) |
| `0x40_1000_0000` | `256 MiB` | PCIe ECAM Configuration Space (`MCFG`) | [`devices/pcie.c`](devices/pcie.c) |
| `0x80_0000_0000` | `512 GiB` | PCIe 64-bit High MMIO BAR Window | [`devices/pcie.c`](devices/pcie.c) |

**PCIe GPEX Bus `00` Endpoints:**
- `00:00.0` — Red Hat GPEX Host Bridge (`1b36:0008`)
- `00:01.0` — VirtIO Network Adapter (`1af4:1000`, WHQL `NetKVM` over `libslirp` NAT + `/.henge/` WebDAV/OAuth)
- `00:02.0` — NVMe 1.4 Controller (`1b36:0010`, Serial `WIN11IOS01`, MSI-X + `hvsparse` backing)
- `00:03.0` — USB 3.0 xHCI Host Controller (`1b36:000d`, Port 1 HID Boot Keyboard + Port 2 Absolute Tablet)
- `00:04.0` — Intel ICH6 High Definition Audio (`8086:2668`, Codec `1af4:0022` Stereo Speaker Out + Stereo Mic In)

---

### Building, Provisioning & Deploying

> **Note:** No disk images (`*.img`, `*.hvsparse`), UEFI firmware binaries (`*.fd`), or Windows/driver ISOs (`*.esd`, `*.iso`, `*.exe`) are stored in git. All large artifacts live exclusively inside `work/` and `build/` (enforced by [`.gitignore`](.gitignore)).

### Prerequisites
- macOS on Apple Silicon (`M1` or newer; developed on M5 Pro) with Xcode, `xcodegen`, `meson`, `ninja`, `pkg-config`, `libslirp`, `llvm`/`lld` (for compiling freestanding `AArch64` Win32 guest helpers), and Python 3.
- An official Microsoft **Windows 11 24H2 ARM64** retail ESD placed at `work/downloads/Win11_24H2_ARM64_en-us.esd`, EDK2 `QEMU_EFI.fd` at `work/code.fd`, and WHQL `virtio-win` `NetKVM` (`w11/ARM64`) drivers.

### 1. Build Engine, Unit Tests, macOS Runner & iOS Static Archive
```bash
# Cross-compile libffi + glib + libslirp for arm64-apple-ios into ios/deps/
./scripts/build_ios_deps.sh

# Build macOS host VM (build/winvm), sparse packer (build/hvsparse), iOS library (build/ios/libwinvm.a), and run core JIT/MMU tests
make -j8 all ios-lib test-core
```

### 2. Provision & Optimize Featherweight Windows 11 24H2 ARM64 Image
```bash
# Unattended WinPE DISM + NetKVM injection + BCDBOOT UEFI NVRAM provisioning -> work/windows11.img + work/vars.fd
/opt/homebrew/bin/python3 scripts/provision_windows_arm64.py

# Offline WinPE DISM bloat removal + SeRestorePrivilege registry hive surgery -> work/windows11_lite.img (1.46 GB idle RAM)
/opt/homebrew/bin/python3 scripts/optimize_windows_lite.py

# Pack into fast zero-skipping sparse container for iOS transfer -> work/windows11.hvsparse
./build/hvsparse pack work/windows11_lite.img work/windows11.hvsparse
```

### 3. Run Locally on macOS (`build/winvm`)
```bash
HV_OAUTH_BRIDGE=1 ./build/winvm \
  --cpus 4 --ram 4608 \
  --bios work/code.fd --vars work/vars.fd \
  --disk work/windows11_lite.img
```

### 4. Build, Install & Launch on Physical iOS 26/27 TXM Hardware (iPhone Duo)
```bash
# Generate Xcode project from ios/project.yml and build Release iphoneos bundle
xcodegen generate --spec ios/project.yml
xcodebuild -project ios/WindowsiOS.xcodeproj -scheme WindowsiOS -configuration Release \
  -sdk iphoneos -derivedDataPath build/DerivedData build

# Install WindowsiOS.app and copy work/windows11.hvsparse + code.fd + vars.fd to Documents/Machines/Win11,
# then launch --start-stopped, bless 384 MiB TXM JIT + 4,608 MiB ledger-exempt RAM via LLDB, and detach cleanly:
xcrun devicectl device install app --device <DEVICE_UDID> \
  build/DerivedData/Build/Products/Release-iphoneos/WindowsiOS.app
./scripts/launch_on_duo.sh <DEVICE_UDID> me.ammaar.windowsios
```

---

### Repository Layout

```text
WindowsiOS/
├── core/         # ARM64-to-ARM64 JIT compiler, 4 KB stage-1 software MMU, ASID HvTlbStash, LSE/LRCPC2 helpers
├── devices/      # UEFI pflash, ACPI 6.3, GICv3 + ITS, PCIe GPEX, NVMe 1.4, USB 3.0 xHCI, Intel HDA, VirtIO-Net, 120Hz Metal fb
├── host/         # Mach entry/exit assembly (enter.S), dual-mapped JIT allocator, CoreAudio full-duplex backend, libslirp NAT, WebDAV/OAuth share, hvsparse
├── ios/          # SwiftUI + UIKit iPhone Duo app (UIHingeInteraction Clamshell/Studio UI, 120Hz MetalDisplayView, SafariSheet OAuth, TXM JIT bridge)
├── scripts/      # Automated iOS dep builder, Windows 11 ARM64 ESD provisioner, Featherweight hive optimizer, and LLDB TXM launcher
├── tools/        # hvsparse CLI, freestanding ARM64 WinPE hive surgery (opt_hive_arm64.c), and WinIOSBrowser.exe OAuth relay (winios_browser_arm64.c)
├── tests/        # Instruction classifier, operand decoder, JIT block, exclusive/LRCPC2 memory, exception, and 4 KB MMU unit test suites
├── docs/images/  # Verified physical iPhone Duo & macOS showcase screenshots
├── LICENSE       # GNU General Public License v2.0 or later (GPL-2.0-or-later)
└── THIRD_PARTY_NOTICES.md
```

---

### License

`WindowsiOS` is free software licensed under the **GNU General Public License v2.0 or later** (`GPL-2.0-or-later`). See [`LICENSE`](LICENSE) for the full license text and [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for complete upstream attributions and third-party license notices.

---

## 中文

### 简介

在**未越狱的现代 iOS** 上，以接近原生的 JIT 速度运行完整的 **Microsoft Windows 11 24H2 ARM64**。已在可折叠机型 **iPhone Duo**（`iPhone19,4` · Apple A20 Pro · iOS 27 TXM）上完成端到端验证，未使用 `Hypervisor.framework`。

### 仅手机模式

本分支（`phone-only`）把 Mac 从流程中移除：在 GitHub Actions 构建 IPA，用 TrollStore / Esign 装到手机，在手机上通过 StikDebug（`stikjit://`）开启 JIT，全部在设备上完成 Windows 的准备与启动。

- 完整说明：[`docs/PHONE_ONLY.md`](docs/PHONE_ONLY.md)
- 应用内向导：`ios/Sources/DeviceSetupView.swift`（JIT → 文件 → 启动）
- 云端构建：`.github/workflows/build-ipa.yml`（未签名 IPA 产物）
- 文件位于 `Documents/Machines/Win11`：`code.fd`、`vars.fd`、`windows11.hvsparse`
- 安装介质构建器（GPT + FAT32，无第三方依赖）：`make test-imgbuild`

### 此前不存在的方案

在 `WindowsiOS` 之前，在未越狱的现代 iOS 上以近原生速度启动并交互式使用**未改动的零售版 Windows 11 24H2 ARM64**（`Build 26100`），连同 **Microsoft Edge**、**Antigravity `2.31.0`**、**Prism x86-64 模拟（`xtajit64.dll`）**、**全双工扬声器 + 麦克风音频**、**可通行 Passkey 的 Google OAuth**，此前并不公开存在：

1. **原生 iOS 无硬件虚拟化**：自 iOS 16.4 起，苹果在原生 iOS 上限制了 `com.apple.developer.kernel.hypervisor`（`Hypervisor.framework`），非越狱 iPhone/iPad 永久失去 EL2 硬件虚拟化（`UTM HV`）。在 iOS 26/27 硬件（如 A20 Pro）上，苹果的 **可信执行监视器（TXM）** 还会对任意 `MAP_JIT` 执行施加严格的硬件页表签名。
2. **解释器模拟器跑 Windows 11 24H2 慢 5–10 倍**：UTM SE 等侧载/商店模拟器回退到 QEMU 的 **TCG 线程解释器**（`TCI`）。纯解释下现代 Windows 11 24H2 要数十分钟才到桌面，也无法交互式驱动 Edge、Antigravity 这类重多进程 Chromium/Electron 栈。
3. **ARM64 二进制翻译此前只面向 macOS / Linux 客户机，没有 Windows NT**：[`Leviidev/Henge`](https://github.com/Leviidev/Henge) 证明了 EL1&0 的 ARM64→ARM64 动态二进制翻译器配软件 MMU 与 TXM 双映射 JIT，可在现代 iPhone 上近原生跑 macOS（`vmapple`，16 KB 页）。但此前没有开源引擎把 TXM ARM64→ARM64 JIT 翻译与 **Windows NT ARM64 内核（`ntoskrnl.exe`）** 所需的一切结合起来：
   - 在 16 KB Darwin 宿主上运行严格的 **4 KB 一级翻译粒度**（`TG0`/`TG1`）；
   - Windows NT 的 **`TCR_EL1.A1 = 1`**：ASID 放在 `TTBR1_EL1[63:48]`，以及 `KiSwapProcess` 内短暂的 `ASID 0` 切换；
   - Windows 11 的 **Prism（`xtajit64.dll`）** 非对齐 `FEAT_LRCPC2`（`LDAPUR`/`STLUR`）内存序语义（`SCTLR_EL1.nAA = 1`）；
   - 一套完整的 **UEFI + ACPI 6.3 + GICv3 LPI/ITS MSI-X + PCIe NVMe + USB 3.0 xHCI + Intel ICH6 HD Audio + WHQL VirtIO-Net** PC 平台，且能从容装进 iOS 的 Jetsam 内存预算。

### 技术要点（7 项硬骨头）

1. **Windows NT 4 KB 软件 MMU 与 `TCR_EL1.A1 = 1` ASID 键控 `HvTlbStash`**：`ntoskrnl.exe` 强制 4 KB 一级粒度；系统寄存器层暴露 Cortex-A76 r4p1 的 `MIDR_EL1`、校准的 `PMCCNTR_EL0`，以及 4 级按特权划分的软件 TLB 表（打包进单条 128 字节缓存行，内核 `PAN` 在用户拷贝间切换时不必冲刷 TLB），配 2 MB / 1 GB 大块 Bloom 过滤器做快速范围 `TLBI`。针对 Windows 把进程 ASID 放进 `TTBR1`、上下文切换时短暂穿过 `ASID 0` 的问题，`hv_mmu_ukey()` 在 `TCR.A1 == 1` 时从 `TTBR1` 读取 ASID 合成规范地址空间键，`ASID == 0` 时显式返回 0；`HvTlbStash` 在上下文切换间以微秒级保存/恢复约 266–313 个活动用户 TLB 槽位，无需重走四级页表。
2. **内联 ARMv8.1 LSE 独占原子操作与 Clang `LDXR`/`LDAXR XZR` 缺陷**：Windows NT 分发器、堆、I/O 管理器每秒数百万次执行无锁 128 位 `SLIST`（`LDXP`/`LDAXP`、`STXP`/`STLXP`）。翻译器把 64/128 位独占直接降为内联 Apple Silicon `LDP` + ARMv8.1 LSE `CASPAL` 快路径。Chromium/Electron 代码常发出 `ldxr xzr, [rn]`（`rt == 31`），而 `31` 在 `LDXR` 中编码 `XZR`、在 `MOV`/`ADD` 中编码 `SP`；翻译器总是先载入暂存 `x6` 并记录，`rt == 31` 时抑制回写，避免冲掉客户机 `SP` 或 CAS 永久失败死锁。
3. **Windows Prism（`xtajit64.dll`）非对齐 `FEAT_LRCPC2` 模拟**：Prism 以 `SCTLR_EL1.nAA = 1` 运行，发出非对齐 `LDAPUR`/`STLUR`/`LDAPR`；而 Apple Silicon 上的 Darwin/XNU 在 EL0 用户空间强制 `nAA = 0`，原生非对齐访问会立刻 `SIGBUS`（`EXC_ARM_DA_ALIGN`）。翻译层对 `HV_MEM_ORDERED` 访问施加内联对齐掩码：对齐指令在 1 条指令内原生内联执行，非对齐则平滑转去 `core/memop.c` 的获取/释放围栏软件辅助例程。
4. **完整 Windows 兼容虚拟硬件平台**：Windows 11 24H2 拒绝 FDT/设备树启动，要求合规的 ServerReady/PC 级 UEFI + ACPI + MSI-X 拓扑。包括双 64 MB flash bank（只读 `HvRam` 代码 + 持久 Intel CFI01 NVRAM，让 `bcdboot` `Boot0001` 项跨重启保留）、程序化 ACPI 6.3 + GICv3 ITS（`RSDP`/`XSDT`/`FADT`/`GTDT`/`MCFG`/`MADT`/`IORT`/`DSDT`）、NVMe 1.4、符合 `USBXHCI.SYS` 的 USB 3.0 xHCI（`ED = 1` 累计传输长度 `EDTLA`、`CC_STALL` 端点挂起恢复）、WHQL `virtio-net`；PCIe 端点宣称 Root Complex 集成端点能力，使 `pci.sys` 接受总线 0 设备。
5. **从零实现 PCIe Intel ICH6 全双工 HD Audio**：Red Hat `virtio-win` 套件没有 Windows `virtio-snd` 驱动。为在 Windows 11 ARM64 实现零驱动安装的即插即用音频，在 `devices/hda.c` 从零搭出完整 **Intel ICH6 高清音频 PCIe 控制器（`8086:2668`，`PCI\CC_0403`）**，配 6 节点全双工 HDA Codec（`1af4:0022`）：Root → 音频功能组 → 立体声 DAC + 扬声器 Pin Complex → 立体声 ADC + 麦克风 Pin Complex；完整 CORB/RIRB 动词环、24.000 MHz `WALCLK`、DMA 位置缓冲、`LPIB` 与分散聚集 BDL 流。Windows 11 首启自动绑定收件箱 `hdaudbus.sys` + `HdAudio.sys`，向 iOS `RemoteIO` 无锁流式播放 48 kHz S16LE，并从 iOS `AudioQueueNewInput` 实时采集麦克风。
6. **384 MiB TXM 双映射 JIT + 4.5 GB 免台账 RAM + 轻量化 Windows 11**：iOS 26/27 TXM 设备上，高于 `0x7000000000` 的可执行 JIT 映射会卡死在硬件。`winios_jit.c` 在 Mach-O 加载时于 `__DATA` 中预留 `0x180000000` 以下的静态零填区，在 `debugserver` 的 `_M<size>,rx` 分配前释放它以申领 **384 MiB RX/RW 双映射 JIT**；`CS_DEBUGGED` 激活期间用 `mach_make_memory_entry_64` + `LEDGER_NO_FOOTPRINT` 预分配 **4,608 MiB（4.5 GB）免 Jetsam 客户机内存**，在 LLDB 分离前保留约 2–3 GB iOS Jetsam 余量。离线 WinPE 加自研无依赖 ARM64 Win32 工具做注册表蜂巢手术，剥离 35+ 个后台 UWP/遥测/Defender/索引器占用与 KVA Shadow 开销，把 Windows 11 24H2 桌面空闲内存压到 **`1.46 GB / 4.5 GB`（约 31.7%）**，4 个 A20 Pro 性能核 vCPU 上 **`89%` WFI 空闲**，打包进紧凑 `hvsparse` 块镜像。
7. **折叠 iPhone Duo 超极本 UI + 原生 iOS `SafariSheet` OAuth 桥**：挂接 iOS 27 的 `UIHingeInteraction` 在两种姿态间流畅切换——折叠笔记本模式（上半 50% 窄边框 Obsidian-Glass Metal 屏盖 + 下半 50% Midnight-Sapphire CNC 甲板，6 行巧克力键盘 + 120 Hz 触感磨砂玻璃多点触控板）；展开开放工作室模式（全屏 Windows 11 平板/桌面画布 + 自动隐藏磨砂指令胶囊）。桌面 IDE（如 Antigravity `2.31.0`）登录时，OAuth `redirect_uri` 指向 Windows 内临时 `http://localhost:<PORT>/oauth-callback`；`WinIOSBrowser.exe`（14 KB 无依赖 `AArch64` Win32 可执行，注册为 `WinIOSHTML`/`MSEdgeHTM`）解析重定向 URI、起客户机 TCP 中继并通过 `/.henge/expose-port` 在双栈 iOS 回环上转发，再调 `/.henge/open-url` 弹出 iOS 原生 **`SFSafariViewController`**，直接复用已有 iOS Safari 的 Google 会话、Passkeys 与 Face ID；令牌回到 Windows 后经 `/.henge/oauth-done` 自动收起页面并触感确认。

### 内存映射与 PCIe 拓扑

| 客户机物理地址 | 大小 | 设备 / 子系统 | 实现 |
| :--- | :--- | :--- | :--- |
| `0x0000_0000` | `64 MiB` | `pflash0` — EDK2 `ArmVirtQemu` UEFI 代码（只读 `HvRam`） | [`devices/pflash.c`](devices/pflash.c) |
| `0x0400_0000` | `64 MiB` | `pflash1` — 持久 Intel CFI01 UEFI 变量存储（`vars.fd`） | [`devices/pflash.c`](devices/pflash.c) |
| `0x0800_0000` | `64 KiB` | ARM GICv3 分发器（`GICD`） | [`devices/gicv3.c`](devices/gicv3.c) |
| `0x0808_0000` | `128 KiB` | ARM GICv3 中断翻译服务（`GIC ITS#0`，LPI MSI-X） | [`devices/gicv3.c`](devices/gicv3.c) |
| `0x080A_0000` | `15 MiB` | ARM GICv3 每 vCPU 重分发器（`GICR`） | [`devices/gicv3.c`](devices/gicv3.c) |
| `0x0900_0000` | `64 KiB` | PrimeCell `PL011` UART、`PL031` RTC、`fw_cfg` + `ramfb`、`PL061` GPIO、ACPI GED | [`devices/winvirt.c`](devices/winvirt.c) |
| `0x1000_0000` | `752 MiB` | PCIe 32 位 MMIO 窗口 + PIO（`0x3EFF0000`） | [`devices/pcie.c`](devices/pcie.c) |
| `0x4000_0000` | `4.5 GiB` | 客户机系统 DRAM（iOS 上 `hv_alloc_no_footprint`） | [`devices/winvirt.c`](devices/winvirt.c) |
| `0x40_1000_0000` | `256 MiB` | PCIe ECAM 配置空间（`MCFG`） | [`devices/pcie.c`](devices/pcie.c) |
| `0x80_0000_0000` | `512 GiB` | PCIe 64 位高 MMIO BAR 窗口 | [`devices/pcie.c`](devices/pcie.c) |

**PCIe GPEX 总线 `00` 端点：**
- `00:00.0` — Red Hat GPEX 主机桥（`1b36:0008`）
- `00:01.0` — VirtIO 网卡（`1af4:1000`，`libslirp` NAT + `/.henge/` WebDAV/OAuth 上的 WHQL `NetKVM`）
- `00:02.0` — NVMe 1.4 控制器（`1b36:0010`，序列号 `WIN11IOS01`，MSI-X + `hvsparse` 后端）
- `00:03.0` — USB 3.0 xHCI 主机控制器（`1b36:000d`，端口 1 HID 启动键盘 + 端口 2 绝对定位平板）
- `00:04.0` — Intel ICH6 高清音频（`8086:2668`，Codec `1af4:0022` 立体声扬声器输出 + 立体声麦克风输入）

### 构建、准备与部署

> 注：磁盘镜像（`*.img`、`*.hvsparse`）、UEFI 固件二进制（`*.fd`）、Windows/驱动 ISO（`*.esd`、`*.iso`、`*.exe`）均不入库，全部只存在于 `work/` 与 `build/`（由 [`.gitignore`](.gitignore) 强制）。

#### 前置条件
- Apple Silicon macOS（M1 或更新；开发机为 M5 Pro），装 Xcode、`xcodegen`、`meson`、`ninja`、`pkg-config`、`libslirp`、`llvm`/`lld`（编译无依赖 `AArch64` Win32 客户机辅助程序）、Python 3。
- 官方 Microsoft **Windows 11 24H2 ARM64** 零售 ESD 放到 `work/downloads/Win11_24H2_ARM64_en-us.esd`；EDK2 `QEMU_EFI.fd` 放到 `work/code.fd`；WHQL `virtio-win` `NetKVM`（`w11/ARM64`）驱动。

#### 1. 构建引擎、单元测试、macOS 运行器与 iOS 静态库
```bash
# 为 arm64-apple-ios 交叉编译 libffi + glib + libslirp 到 ios/deps/
./scripts/build_ios_deps.sh

# 构建 macOS 主机 VM（build/winvm）、稀疏打包器（build/hvsparse）、iOS 库（build/ios/libwinvm.a），并跑核心 JIT/MMU 测试
make -j8 all ios-lib test-core
```

#### 2. 准备并优化轻量化 Windows 11 24H2 ARM64 镜像
```bash
# 无人值守 WinPE DISM + NetKVM 注入 + BCDBOOT UEFI NVRAM 准备 -> work/windows11.img + work/vars.fd
/opt/homebrew/bin/python3 scripts/provision_windows_arm64.py

# 离线 WinPE DISM 去臃肿 + SeRestorePrivilege 注册表蜂巢手术 -> work/windows11_lite.img（1.46 GB 空闲 RAM）
/opt/homebrew/bin/python3 scripts/optimize_windows_lite.py

# 打包为 iOS 传输用的零跳过稀疏容器 -> work/windows11.hvsparse
./build/hvsparse pack work/windows11_lite.img work/windows11.hvsparse
```

#### 3. macOS 本地运行（`build/winvm`）
```bash
HV_OAUTH_BRIDGE=1 ./build/winvm   --cpus 4 --ram 4608   --bios work/code.fd --vars work/vars.fd   --disk work/windows11_lite.img
```

#### 4. 在实体 iOS 26/27 TXM 硬件（iPhone Duo）上构建、安装与启动
```bash
# 从 ios/project.yml 生成 Xcode 工程并构建 Release iphoneos 包
xcodegen generate --spec ios/project.yml
xcodebuild -project ios/WindowsiOS.xcodeproj -scheme WindowsiOS -configuration Release   -sdk iphoneos -derivedDataPath build/DerivedData build

# 安装 WindowsiOS.app，把 work/windows11.hvsparse + code.fd + vars.fd 拷到 Documents/Machines/Win11，
# 然后以 --start-stopped 启动，经 LLDB 授予 384 MiB TXM JIT + 4,608 MiB 免台账 RAM，并干净分离：
xcrun devicectl device install app --device <DEVICE_UDID>   build/DerivedData/Build/Products/Release-iphoneos/WindowsiOS.app
./scripts/launch_on_duo.sh <DEVICE_UDID> me.ammaar.windowsios
```

### 仓库结构

```text
WindowsiOS/
├── core/         # ARM64→ARM64 JIT 编译器、4 KB 一级软件 MMU、ASID HvTlbStash、LSE/LRCPC2 辅助
├── devices/      # UEFI pflash、ACPI 6.3、GICv3 + ITS、PCIe GPEX、NVMe 1.4、USB 3.0 xHCI、Intel HDA、VirtIO-Net、120Hz Metal fb
├── host/         # Mach 进入/退出汇编（enter.S）、双映射 JIT 分配器、CoreAudio 全双工后端、libslirp NAT、WebDAV/OAuth 共享、hvsparse
├── ios/          # SwiftUI + UIKit iPhone Duo 应用（UIHingeInteraction 笔记本/工作室 UI、120Hz MetalDisplayView、SafariSheet OAuth、TXM JIT 桥）
├── scripts/      # iOS 依赖自动构建、Windows 11 ARM64 ESD 准备、轻量化蜂巢优化、LLDB TXM 启动器
├── tools/        # hvsparse CLI、无依赖 ARM64 WinPE 蜂巢手术（opt_hive_arm64.c）、WinIOSBrowser.exe OAuth 中继（winios_browser_arm64.c）
├── tests/        # 指令分类器、操作数解码器、JIT 块、独占/LRCPC2 内存、异常、4 KB MMU 单元测试套件
├── docs/images/  # 已验证的实体 iPhone Duo 与 macOS 展示截图
├── LICENSE       # GNU General Public License v2.0 or later（GPL-2.0-or-later）
└── THIRD_PARTY_NOTICES.md
```

### 上游致谢

`WindowsiOS` 离不开 iOS 虚拟化、二进制翻译与固件社区的开创性开源工作。完整许可声明与署名见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)：[`Leviidev/Henge`](https://github.com/Leviidev/Henge)（GPL-2.0-or-later，基础 ARM64→ARM64 DBT、软件 MMU、间接分支/返回缓存、WebDAV 传输、TXM 双映射 JIT 基底）、[`Leviidev/Husk`](https://github.com/Leviidev/Husk)（ARM64 BT 架构、libslirp 交叉编译补丁、设备端 JIT 辅助）、[`mxhm11cr/LinuxRunner`](https://github.com/mxhm11cr/LinuxRunner)（早期 ARM64 客户机 Bring-up 模式与 iOS 运行时/Jetsam 纪律）、[`StephenDev0/StikDebug`](https://github.com/StephenDev0/StikDebug) / `StikJIT`（MPL-2.0 / BSD-3-Clause）与 [`jkcoxson/idevice`](https://github.com/jkcoxson/idevice)（MIT，设备端 TXM 调试附着、RX/RW 页授权、`CS_DEBUGGED` 免台账内存）、[`libslirp`](https://gitlab.freedesktop.org/slirp/libslirp)（BSD-3-Clause，免 root 用户态 TCP/IP、DHCP、DNS NAT）、[TianoCore EDK2 `ArmVirtQemu`](https://github.com/tianocore/edk2)（BSD-2-Clause-Patent，`AARCH64` UEFI 固件）、[Red Hat `virtio-win`（`NetKVM`）](https://github.com/virtio-win/kvm-guest-drivers-windows)（BSD-3-Clause / GPL-2.0，WHQL 签名 Windows 11 ARM64 VirtIO 网卡驱动）。

### 许可

`WindowsiOS` 为自由软件，按 **GNU 通用公共许可证 v2.0 或更高**（`GPL-2.0-or-later`）发布。完整文本见 [`LICENSE`](LICENSE)；完整上游署名与第三方许可声明见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

---

## 日本語

### WindowsiOS について

**脱獄なしの現代 iOS** 上で、近原生 JIT 速度で完全な **Microsoft Windows 11 24H2 ARM64** を動かします。折りたたみ **iPhone Duo**（`iPhone19,4` · Apple A20 Pro · iOS 27 TXM）でエンドツーエンド検証済み、`Hypervisor.framework` は未使用です。

### スマホオンリーモード

このブランチ（`phone-only`）は Mac を経路から外します：GitHub Actions で IPA をビルドし、TrollStore / Esign で端末にインストール、StikDebug（`stikjit://`）で端末上から JIT を有効化し、Windows のプロビジョニングと起動をすべてデバイス上で完結します。

- 完全手順：[`docs/PHONE_ONLY.md`](docs/PHONE_ONLY.md)
- アプリ内ウィザード：`ios/Sources/DeviceSetupView.swift`（JIT → ファイル → 起動）
- クラウドビルド：`.github/workflows/build-ipa.yml`（未署名 IPA 成果物）
- ファイルは `Documents/Machines/Win11`：`code.fd`、`vars.fd`、`windows11.hvsparse`
- インストールメディアビルダ（GPT + FAT32、第三者依存なし）：`make test-imgbuild`

### 概要

- ネイティブ iOS にはハードウェアハイパーバイザがありません（iOS 16.4 で `Hypervisor.framework` が制限、TXM が任意 `MAP_JIT` をハードウェア署名）。
- インタプリタエミュレータは Windows 11 24H2 には 5–10 倍遅く、TCG 解釈ではデスクトップ到達まで数十分、重多プロセス Chromium/Electron は操作不能です。
- ARM64 バイナリトランスレーションはこれまで macOS / Linux ゲスト向けで、Windows NT 向けはありませんでした。本リポジトリは TXM ARM64→ARM64 JIT と Windows NT ARM64 カーネルが要求する 4 KB 粒度、`TCR_EL1.A1 = 1` ASID、非对齐 `FEAT_LRCPC2`、完全な UEFI/ACPI/GICv3/NVMe/xHCI/HDA/VirtIO-Net を統合します。

### 技術の要点

1. **4 KB ソフトウェア MMU と ASID キー `HvTlbStash`**：`TCR.A1 == 1` 時に `TTBR1` から ASID を読み、`ASID 0` を明示的に除外。文脈切替間に 266–313 スロットをマイクロ秒で保存/復元。
2. **インライン LSE アトミックスと `LDXR XZR` 対策**：128 ビット `SLIST` を `LDP` + `CASPAL` に降格。`rt == 31` 時は書き戻しを抑制し、`SP` 上書きと CAS 無限失敗を回避。
3. **Prism 非对齐 LRCPC2 エミュレーション**：Darwin EL0 は `nAA = 0` のため非对齐原生アクセスは `SIGBUS`。整列命令はネイティブインライン、非对齐はソフトフェンス補助へ分岐。
4. **Windows 互換仮想ハードウェア**：二重 64 MB flash、ACPI 6.3 + GICv3 ITS、NVMe 1.4、`USBXHCI.SYS` 準拠 xHCI、WHQL virtio-net。
5. **Intel ICH6 HD Audio をゼロから実装**：6 ノード全二重コーデック、CORB/RIRB 動詞リング、DMA 位置バッファ。Windows 11 受信トレイドライバが自動バインド。
6. **384 MiB TXM 双マップ JIT + 4.5 GB 免台帳 RAM + 軽量 Windows 11**：`__DATA` で低 VA 領域を予約、`CS_DEBUGGED` 中に `LEDGER_NO_FOOTPRINT` で 4.5 GB を事前確保。オフライン WinPE で蜂巢手術し、アイドル RAM を **1.46 GB / 4.5 GB（約 31.7%）**、4 vCPU で **89% WFI アイドル** に圧縮。
7. **折りたたみ UI + ネイティブ `SafariSheet` OAuth ブリッジ**：`UIHingeInteraction` でクラムシェル/スタジオ態勢を切替。`WinIOSBrowser.exe` が `localhost` OAuth リダイレクトを解析し、`SFSafariViewController` で Google セッション・Passkeys・Face ID を再利用。

### ビルド概要

- 前提：Apple Silicon macOS（M1+）、Xcode、`xcodegen`、`meson`、`ninja`、`pkg-config`、`libslirp`、`llvm`/`lld`、Python 3。
- 依存ビルド：`./scripts/build_ios_deps.sh`
- 全体ビルド + テスト：`make -j8 all ios-lib test-core`
- イメージ準備・最適化：`scripts/provision_windows_arm64.py` → `scripts/optimize_windows_lite.py` → `./build/hvsparse pack`
- macOS 実行：`HV_OAUTH_BRIDGE=1 ./build/winvm --cpus 4 --ram 4608 --bios work/code.fd --vars work/vars.fd --disk work/windows11_lite.img`
- 実機：`xcodegen generate --spec ios/project.yml` → `xcodebuild ... Release iphoneos` → `devicectl device install app` → `./scripts/launch_on_duo.sh`

> 詳細な手順・メモリマップ・PCIe トポロジ・リポジトリ構成・ライセンスは「中文」セクションを参照してください。

### ライセンス

**GPL-2.0-or-later**。詳細は [`LICENSE`](LICENSE)、第三者帰属は [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

---

## 한국어

### WindowsiOS 소개

**탈옥 없는 현대 iOS**에서 근원접속 JIT 속도로 전체 **Microsoft Windows 11 24H2 ARM64**를 실행합니다. 폴더블 **iPhone Duo**(`iPhone19,4` · Apple A20 Pro · iOS 27 TXM)에서 종단 간 검증 완료, `Hypervisor.framework`를 사용하지 않았습니다.

### 폰 전용 모드

이 브랜치(`phone-only`)는 Mac을 절차에서 제외합니다. GitHub Actions로 IPA를 빌드하고, TrollStore / Esign으로 기기에 설치한 뒤, StikDebug(`stikjit://`)로 기기에서 JIT를 켜고 Windows 프로비저닝과 부팅을 모두 기기에서 완료합니다.

- 전체 절차: [`docs/PHONE_ONLY.md`](docs/PHONE_ONLY.md)
- 앱 내 마법사: `ios/Sources/DeviceSetupView.swift`(JIT → 파일 → 부팅)
- 클라우드 빌드: `.github/workflows/build-ipa.yml`(서명 없는 IPA 산출물)
- 파일 위치: `Documents/Machines/Win11`(`code.fd`, `vars.fd`, `windows11.hvsparse`)
- 설치 미디어 빌더(GPT + FAT32, 타 의존 없음): `make test-imgbuild`

### 개요

- 네이티브 iOS에는 하이퍼바이저가 없습니다(iOS 16.4에서 `Hypervisor.framework` 제한, TXM이 임의 `MAP_JIT`에 하드웨어 서명 적용).
- 인터프리터 에뮬레이터는 Windows 11 24H2에서 5–10배 느리며, TCG 해석으로는 데스크톱 진입까지 수십 분, 무거운 다중 프로세스 Chromium/Electron은 조작 불가입니다.
- ARM64 바이너리 트랜스레이션은 지금까지 macOS / Linux 게스트 대상이었고 Windows NT 대상은 없었습니다. 이 리포지토리는 TXM ARM64→ARM64 JIT와 Windows NT ARM64 커널이 요구하는 4 KB 그래뉴일, `TCR_EL1.A1 = 1` ASID, 비정렬 `FEAT_LRCPC2`, 완전한 UEFI/ACPI/GICv3/NVMe/xHCI/HDA/VirtIO-Net을 통합합니다.

### 기술 핵심 요약

1. **4 KB 소프트웨어 MMU와 ASID 키 `HvTlbStash`**: `TCR.A1 == 1`일 때 `TTBR1`에서 ASID를 읽고 `ASID 0`을 명시적으로 제외. 컨텍스트 전환 간 266–313 슬롯을 마이크로초에 저장/복원.
2. **인라인 LSE 아토믹과 `LDXR XZR` 대응**: 128비트 `SLIST`를 `LDP` + `CASPAL`로 낮춤. `rt == 31`일 때 쓰기 되돌림을 억제해 `SP` 덮어쓰기와 CAS 무한 실패 방지.
3. **Prism 비정렬 LRCPC2 에뮬레이션**: Darwin EL0는 `nAA = 0`이라 비정렬 네이티브 접근 시 `SIGBUS`. 정렬 명령은 네이티브 인라인, 비정렬은 소프트 펜스 보조로 분기.
4. **Windows 호환 가상 하드웨어**: 이중 64 MB flash, ACPI 6.3 + GICv3 ITS, NVMe 1.4, `USBXHCI.SYS` 준수 xHCI, WHQL virtio-net.
5. **Intel ICH6 HD Audio를 처음부터 구현**: 6노드 전이중 코덱, CORB/RIRB 동사 링, DMA 위치 버퍼. Windows 11 인박스 드라이버가 자동 바인딩.
6. **384 MiB TXM 이중 매핑 JIT + 4.5 GB 면제 RAM + 경량 Windows 11**: `__DATA`에서 저 VA 영역 예약, `CS_DEBUGGED` 중 `LEDGER_NO_FOOTPRINT`로 4.5 GB 사전 확보. 오프라인 WinPE로 하이브 수술해 유휴 RAM을 **1.46 GB / 4.5 GB(약 31.7%)**, 4 vCPU에서 **89% WFI 유휴**로 압축.
7. **폴더블 UI + 네이티브 `SafariSheet` OAuth 브릿지**: `UIHingeInteraction`으로 클램셸/스튜디오 자세 전환. `WinIOSBrowser.exe`가 `localhost` OAuth 리다이렉트를 분석하고 `SFSafariViewController`로 Google 세션·Passkeys·Face ID를 재사용.

### 빌드 개요

- 전제: Apple Silicon macOS(M1+), Xcode, `xcodegen`, `meson`, `ninja`, `pkg-config`, `libslirp`, `llvm`/`lld`, Python 3.
- 의존 빌드: `./scripts/build_ios_deps.sh`
- 전체 빌드 + 테스트: `make -j8 all ios-lib test-core`
- 이미지 준비·최적화: `scripts/provision_windows_arm64.py` → `scripts/optimize_windows_lite.py` → `./build/hvsparse pack`
- macOS 실행: `HV_OAUTH_BRIDGE=1 ./build/winvm --cpus 4 --ram 4608 --bios work/code.fd --vars work/vars.fd --disk work/windows11_lite.img`
- 실기: `xcodegen generate --spec ios/project.yml` → `xcodebuild ... Release iphoneos` → `devicectl device install app` → `./scripts/launch_on_duo.sh`

> 전체 절차·메모리 맵·PCIe 토폴로지·리포지토리 구성·라이선스는 「中文」섹션을 참고하세요.

### 라이선스

**GPL-2.0-or-later**. 자세한 내용은 [`LICENSE`](LICENSE), 제3자 귀속은 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
