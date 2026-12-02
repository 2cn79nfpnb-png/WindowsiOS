// SPDX-License-Identifier: GPL-2.0-or-later
//
// DeviceProfile.swift
// 上游是按 iPhone Duo（折叠机、12GB、铰链）调的。这里做一层设备画像，
// 让直板机走到「全屏 + 浮动键盘」这一套，而不是硬塞半屏键盘底座。

import SwiftUI
import UIKit

@MainActor
final class DeviceProfile: ObservableObject {

    static let shared = DeviceProfile()

    /// 一旦有设备上报过铰链状态，就永久记住。折叠机上报 1/2/3，直板机永远 0。
    @Published private(set) var hasHinge: Bool
    let isPad: Bool
    let physicalMemoryMB: UInt64
    let screenPoints: CGSize

    private init() {
        hasHinge = UserDefaults.standard.bool(forKey: "winios.hasHinge")
        isPad = UIDevice.current.userInterfaceIdiom == .pad
        physicalMemoryMB = ProcessInfo.processInfo.physicalMemory >> 20
        let b = UIScreen.main.nativeBounds.size
        let s = UIScreen.main.scale
        screenPoints = CGSize(width: b.width / s, height: b.height / s)
        // 把内存上限交给 C 侧，避免两边各算一套
        winios_set_guest_ram_ceiling(guestRAMCeilingMB)
    }

    var isSlabPhone: Bool { !isPad && !hasHinge }

    func noteHinge(statusRaw: Int) {
        guard !hasHinge, statusRaw != 0 else { return }
        hasHinge = true
        UserDefaults.standard.set(true, forKey: "winios.hasHinge")
    }

    /// 客户机内存上限。这条规则和 winios_jit.c 里的候选表一致：
    /// 物理内存至少留一半给 iOS 自己和 JIT 区，否则前台一崩就是 jetsam。
    var guestRAMCeilingMB: UInt64 {
        switch physicalMemoryMB {
        case ..<4600:  return 1536      // 4GB 机型：勉强能开机，别指望桌面流畅
        case ..<7000:  return 2560      // 6GB
        case ..<9000:  return 3584      // 8GB
        default:       return 4608      // 12GB 及以上
        }
    }

    /// 直板机横屏时给 Windows 让出的高度（浮动工具条 + Home 指示条）
    var slabChromeInset: CGFloat {
        isSlabPhone ? 44 : 0
    }
}
