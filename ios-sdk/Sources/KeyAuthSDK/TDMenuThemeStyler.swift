// ios-sdk/Sources/KeyAuthSDK/TDMenuThemeStyler.swift
#if canImport(UIKit)
import ObjectiveC
import UIKit

extension Notification.Name {
    static let ktaovFullSlotDidChange = Notification.Name("KTAOVFullSlotDidChange")
    static let ktaovEquipmentOrderDidChange = Notification.Name("KTAOVEquipmentOrderDidChange")
    static let ktaovMoveEquipRequest = Notification.Name("KTAOVMoveEquipRequest")
    static let ktaovToggleEquipRequest = Notification.Name("KTAOVToggleEquipRequest")
    static let ktaovToggleAimRequest = Notification.Name("KTAOVToggleAimRequest")
    static let ktaovToggleAutoSellRequest = Notification.Name("KTAOVToggleAutoSellRequest")
}

/// Applies Midnight Indigo + Cyan Dark Glass styling, drag-and-drop equipment reordering,
/// and the "Chỉ đổi khi full đồ" checkbox option to KTAOV.framework's TDMenuController at runtime.
@MainActor
enum TDMenuThemeStyler {
    private static var swizzled = false
    private static var observersInstalled = false
    private static var isApplying = false
    private static var didSyncNativeDefaults = false
    private static var hasAppliedTheme = false
    private static var coordAssocKey: UInt8 = 0
    private static var styledBlurAssocKey: UInt8 = 0

    static let fullSlotKey = "fullslot"
    static let fullSlotTileID = "ktaov-fullslot-option"
    static let fix3yKey = "fix3y"
    static let antiHistoryTileID = "ktaov-antihistory-option"
    static let dragHandleID = "ktaov-drag-handle"
    static let equipTileID = "equipment-tile"

    private static let panelBg = UIColor(red: 0.043, green: 0.063, blue: 0.129, alpha: 0.97)
    private static let sidebarBg = UIColor(red: 0.027, green: 0.043, blue: 0.094, alpha: 0.98)
    private static let cardBg = UIColor(red: 0.075, green: 0.106, blue: 0.208, alpha: 0.96)
    private static let cyanAccent = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0)
    private static let indigoAccent = UIColor(red: 0.388, green: 0.400, blue: 0.945, alpha: 1.0)
    private static let borderStroke = UIColor(red: 0.165, green: 0.235, blue: 0.431, alpha: 1.0)
    private static let ruleStroke = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.32)
    private static let topGlowID = "ktaov-top-glow"

    static func installIfNeeded() {
        ensureFullSlotDefault(applyToNative: false)
        ensureFix3yDefault(applyToNative: false)
        installNotificationObservers()

        guard !swizzled else { return }
        swizzled = true

        if let tdMenuClass: AnyClass = objc_getClass("TDMenuController") as? AnyClass {
            for selName in ["loadView", "buildPage", "layoutMenu"] {
                swizzleVoidNoArg(cls: tdMenuClass, selectorName: selName, lightSyncOnly: false)
            }
            swizzleVoidNoArg(cls: tdMenuClass, selectorName: "refreshState", lightSyncOnly: true)
            swizzleSetMenuVisible(cls: tdMenuClass)
        }

        if let navBtnClass: AnyClass = objc_getClass("TDNavButton") as? AnyClass {
            swizzleNavSetAccent(cls: navBtnClass)
            swizzleNavLayoutSubviews(cls: navBtnClass)
        }

        if #available(iOS 14.0, *), ProcessInfo.processInfo.isiOSAppOnMac {
            // macOS Designed for iPad wraps UITextField (secureTextEntry) in an AppKit text host
            // that intercepts pointer clicks and does not hide overlays from macOS screenshots.
            UserDefaults.standard.set(false, forKey: "HideHacker")
            if let hostClass: AnyClass = objc_getClass("TDCaptureHost") as? AnyClass {
                swizzleCaptureHostOnMac(cls: hostClass)
            }
        }
    }

    static func applyToSharedTDMenu() {
        guard let sharedVC = sharedTDMenuController() else { return }
        applyTheme(to: sharedVC)
    }

    private static func sharedTDMenuController() -> UIViewController? {
        guard let tdClass: AnyClass = objc_getClass("TDMenuController") as? AnyClass else { return nil }
        let sharedSel = NSSelectorFromString("shared")
        guard (tdClass as AnyObject).responds(to: sharedSel) else { return nil }
        return (tdClass as AnyObject).perform(sharedSel)?.takeUnretainedValue() as? UIViewController
    }

    // MARK: - Full-Slot Option & KTAOV Runtime Bridge

    static func isFullSlotEnabled() -> Bool {
        let ud = UserDefaults.standard
        if ud.object(forKey: fullSlotKey) == nil {
            return true
        }
        return ud.bool(forKey: fullSlotKey)
    }

    static func setFullSlotEnabled(_ enabled: Bool, notifyOverlay: Bool = true) {
        let ud = UserDefaults.standard
        ud.set(enabled, forKey: fullSlotKey)
        ud.synchronize()
        applyFullSlotToKTAOV(enabled)
        if let vc = sharedTDMenuController(), vc.isViewLoaded {
            if let row = findView(in: vc.view, accessibilityIdentifier: fullSlotTileID) as? KTOptionRow {
                row.syncState(enabled)
            }
        }
        if notifyOverlay {
            NotificationCenter.default.post(name: .ktaovFullSlotDidChange, object: nil, userInfo: ["enabled": enabled])
        }
    }

    static func isFix3yEnabled() -> Bool {
        let ud = UserDefaults.standard
        if ud.object(forKey: fix3yKey) == nil {
            return true
        }
        return ud.bool(forKey: fix3yKey)
    }

    static func setFix3yEnabled(_ enabled: Bool) {
        let ud = UserDefaults.standard
        ud.set(enabled, forKey: fix3yKey)
        ud.synchronize()
        applyFix3yToKTAOV(enabled)
        if let vc = sharedTDMenuController(), vc.isViewLoaded,
           let row = findView(in: vc.view, accessibilityIdentifier: antiHistoryTileID) as? KTOptionRow {
            row.syncState(enabled)
        }
    }

    private static func ensureFix3yDefault(applyToNative: Bool = true) {
        let ud = UserDefaults.standard
        if ud.object(forKey: fix3yKey) == nil {
            ud.set(true, forKey: fix3yKey)
            ud.synchronize()
        }
        if applyToNative {
            applyFix3yToKTAOV(ud.bool(forKey: fix3yKey))
        }
    }

    private static func applyFix3yToKTAOV(_ enabled: Bool) {
        guard let slide = ktaovSlide(),
              let rawPtr = UnsafeRawPointer(bitPattern: slide + 0x243c0bc) else { return }
        typealias SetFeatureFn = @convention(c) (NSString, Double) -> Void
        let fn = unsafeBitCast(rawPtr, to: SetFeatureFn.self)
        fn("fix3y", enabled ? 1.0 : 0.0)
    }

    private static func ensureFullSlotDefault(applyToNative: Bool = true) {
        let ud = UserDefaults.standard
        if ud.object(forKey: fullSlotKey) == nil {
            ud.set(true, forKey: fullSlotKey)
            ud.synchronize()
        }
        if applyToNative {
            applyFullSlotToKTAOV(ud.bool(forKey: fullSlotKey))
        }
    }

    private static func ktaovSlide() -> UInt? {
        guard let tdClass: AnyClass = objc_getClass("TDMenuController") as? AnyClass else { return nil }
        let heldSel = NSSelectorFromString("equipmentHeld:")
        guard let method = class_getInstanceMethod(tdClass, heldSel) else { return nil }
        let impAddr = UInt(bitPattern: method_getImplementation(method))
        let kEquipmentHeldOffset: UInt = 0x24275b8
        guard impAddr > kEquipmentHeldOffset else { return nil }
        let slide = impAddr - kEquipmentHeldOffset
        // Mach-O ASLR slide is always page-aligned (4KB / 16KB)
        guard (slide & 0xFFF) == 0 else { return nil }
        return slide
    }

    private static func ktaovConfigPointer() -> UnsafeMutablePointer<UInt8>? {
        guard let slide = ktaovSlide() else { return nil }
        let fnAddr = slide + 0x2433fe4
        guard let rawPtr = UnsafeRawPointer(bitPattern: fnAddr) else { return nil }
        typealias GetCfgFn = @convention(c) () -> UnsafeMutablePointer<UInt8>?
        let fn = unsafeBitCast(rawPtr, to: GetCfgFn.self)
        return fn()
    }

    private static func applyFullSlotToKTAOV(_ enabled: Bool) {
        guard let cfg = ktaovConfigPointer() else { return }
        // AutoEquipmentConfig + 0x02 == fullslot byte
        cfg[2] = enabled ? 1 : 0
    }

    static func reorderEquipment(from fromIdx: Int, to toIdx: Int, on menuVC: UIViewController? = nil, rebuild: Bool = true) {
        guard (0..<8).contains(fromIdx), (0..<8).contains(toIdx), fromIdx != toIdx else { return }

        var usedNative = false
        if let slide = ktaovSlide(),
           let rawPtr = UnsafeRawPointer(bitPattern: slide + 0x243f598) {
            typealias MoveFn = @convention(c) (Int, Int) -> Void
            let fn = unsafeBitCast(rawPtr, to: MoveFn.self)
            fn(fromIdx, toIdx)
            usedNative = true
        }

        if !usedNative {
            let ud = UserDefaults.standard
            var indices = (ud.array(forKey: "selectedItemIndices") as? [Int]) ?? Array(0..<8)
            var states = (ud.array(forKey: "itemEnabledStates") as? [Bool]) ?? Array(repeating: true, count: 8)
            if indices.count == 8 && states.count == 8 {
                let movedIdx = indices.remove(at: fromIdx)
                let movedState = states.remove(at: fromIdx)
                indices.insert(movedIdx, at: toIdx)
                states.insert(movedState, at: toIdx)
                ud.set(indices, forKey: "selectedItemIndices")
                ud.set(states, forKey: "itemEnabledStates")
                ud.synchronize()
            }
        }

        if rebuild, let targetVC = menuVC ?? sharedTDMenuController() {
            let buildSel = NSSelectorFromString("buildPage")
            if targetVC.responds(to: buildSel) {
                _ = targetVC.perform(buildSel)
            }
        }

        NotificationCenter.default.post(name: .ktaovEquipmentOrderDidChange, object: nil)
    }

    static func toggleEquipment(at index: Int, rebuild: Bool = true) {
        guard (0..<8).contains(index) else { return }
        if let cfg = ktaovConfigPointer() {
            let cur = cfg[0x24 + index] != 0
            let nextVal: UInt8 = cur ? 0 : 1
            cfg[0x24 + index] = nextVal
            let ud = UserDefaults.standard
            var states = (ud.array(forKey: "itemEnabledStates") as? [Bool]) ?? Array(repeating: false, count: 8)
            if states.count == 8 {
                states[index] = (nextVal != 0)
                ud.set(states, forKey: "itemEnabledStates")
                ud.synchronize()
            }
        } else {
            let ud = UserDefaults.standard
            var states = (ud.array(forKey: "itemEnabledStates") as? [Bool]) ?? Array(repeating: false, count: 8)
            if states.count == 8 {
                states[index].toggle()
                ud.set(states, forKey: "itemEnabledStates")
                ud.synchronize()
            }
        }
        if rebuild, let targetVC = sharedTDMenuController() {
            let buildSel = NSSelectorFromString("buildPage")
            if targetVC.responds(to: buildSel) {
                _ = targetVC.perform(buildSel)
            }
        }
    }

    static func toggleAim() {
        if let vc = sharedTDMenuController() {
            let toggleSel = NSSelectorFromString("toggleAim")
            if vc.responds(to: toggleSel) {
                _ = vc.perform(toggleSel)
                return
            }
        }
        let ud = UserDefaults.standard
        let nextVal = !ud.bool(forKey: "AimSkill")
        if let slide = ktaovSlide(),
           let rawPtr = UnsafeRawPointer(bitPattern: slide + 0x243c0bc) {
            typealias SetFeatureFn = @convention(c) (NSString, Double) -> Void
            let fn = unsafeBitCast(rawPtr, to: SetFeatureFn.self)
            fn("AimSkill", nextVal ? 1.0 : 0.0)
        } else {
            ud.set(nextVal, forKey: "AimSkill")
            ud.synchronize()
        }
        NotificationCenter.default.post(name: Notification.Name("TDFeatureStateDidChange"), object: nil)
        if let vc = sharedTDMenuController() {
            let refreshSel = NSSelectorFromString("refreshState")
            if vc.responds(to: refreshSel) {
                _ = vc.perform(refreshSel)
            }
        }
    }

    static func toggleAutoSell() {
        let ud = UserDefaults.standard
        let cfg = ktaovConfigPointer()
        let currentOn: Bool
        if let cfg {
            currentOn = cfg[0] != 0
        } else {
            currentOn = ud.bool(forKey: "TDAutoEquipment") || ud.bool(forKey: "doiitem")
        }
        let nextVal = !currentOn

        if let slide = ktaovSlide(),
           let rawPtr = UnsafeRawPointer(bitPattern: slide + 0x243c0bc) {
            typealias SetFeatureFn = @convention(c) (NSString, Double) -> Void
            let fn = unsafeBitCast(rawPtr, to: SetFeatureFn.self)
            fn("TDAutoEquipment", nextVal ? 1.0 : 0.0)
            ud.set(nextVal, forKey: "TDAutoEquipment")
            ud.synchronize()
        } else {
            if let cfg {
                let byteVal: UInt8 = nextVal ? 1 : 0
                cfg[0] = byteVal
                cfg[1] = byteVal
                cfg[3] = byteVal
            }
            ud.set(nextVal, forKey: "TDAutoEquipment")
            ud.set(nextVal, forKey: "doiitem")
            ud.set(nextVal, forKey: "muaitem")
            ud.set(nextVal ? 1.0 : 0.0, forKey: "checktime")
            ud.synchronize()
        }

        NotificationCenter.default.post(name: Notification.Name("TDFeatureStateDidChange"), object: nil)
        if let vc = sharedTDMenuController() {
            let refreshSel = NSSelectorFromString("refreshState")
            if vc.responds(to: refreshSel) {
                _ = vc.perform(refreshSel)
            }
        }
    }

    private static func installNotificationObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true

        NotificationCenter.default.addObserver(
            forName: .ktaovFullSlotDidChange,
            object: nil,
            queue: .main
        ) { note in
            guard let val = note.userInfo?["enabled"] as? Bool else { return }
            MainActor.assumeIsolated {
                applyFullSlotToKTAOV(val)
                if let vc = sharedTDMenuController(), vc.isViewLoaded,
                   let row = findView(in: vc.view, accessibilityIdentifier: fullSlotTileID) as? KTOptionRow {
                    row.syncState(val)
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: .ktaovMoveEquipRequest,
            object: nil,
            queue: .main
        ) { note in
            guard let fromIdx = note.userInfo?["from"] as? Int,
                  let toIdx = note.userInfo?["to"] as? Int else { return }
            MainActor.assumeIsolated {
                reorderEquipment(from: fromIdx, to: toIdx, on: sharedTDMenuController(), rebuild: true)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .ktaovToggleEquipRequest,
            object: nil,
            queue: .main
        ) { note in
            guard let idx = note.userInfo?["index"] as? Int else { return }
            MainActor.assumeIsolated {
                toggleEquipment(at: idx, rebuild: true)
            }
        }

        NotificationCenter.default.addObserver(
            forName: .ktaovToggleAimRequest,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                toggleAim()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .ktaovToggleAutoSellRequest,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                toggleAutoSell()
            }
        }
    }

    // MARK: - Method Swizzles

    private static func swizzleVoidNoArg(cls: AnyClass, selectorName: String, lightSyncOnly: Bool) {
        let sel = NSSelectorFromString(selectorName)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let origIMP = method_getImplementation(method)
        typealias OrigFn = @convention(c) (AnyObject, Selector) -> Void
        let origFn = unsafeBitCast(origIMP, to: OrigFn.self)

        let block: @convention(block) (AnyObject) -> Void = { instance in
            origFn(instance, sel)
            if let vc = instance as? UIViewController {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        if lightSyncOnly {
                            syncFullSlotRowOnly(in: vc)
                        } else {
                            applyTheme(to: vc)
                        }
                    }
                } else {
                    DispatchQueue.main.async {
                        if lightSyncOnly {
                            syncFullSlotRowOnly(in: vc)
                        } else {
                            applyTheme(to: vc)
                        }
                    }
                }
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleSetMenuVisible(cls: AnyClass) {
        let sel = NSSelectorFromString("setMenuVisible:")
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let origIMP = method_getImplementation(method)
        typealias OrigFn = @convention(c) (AnyObject, Selector, Bool) -> Void
        let origFn = unsafeBitCast(origIMP, to: OrigFn.self)

        let block: @convention(block) (AnyObject, Bool) -> Void = { instance, visible in
            origFn(instance, sel, visible)
            guard visible else { return }
            if let vc = instance as? UIViewController {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        if hasAppliedTheme {
                            syncFullSlotRowOnly(in: vc)
                        } else {
                            applyTheme(to: vc)
                        }
                    }
                } else {
                    DispatchQueue.main.async {
                        if hasAppliedTheme {
                            syncFullSlotRowOnly(in: vc)
                        } else {
                            applyTheme(to: vc)
                        }
                    }
                }
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleNavSetAccent(cls: AnyClass) {
        let sel = NSSelectorFromString("setAccent:")
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let origIMP = method_getImplementation(method)
        typealias OrigFn = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let origFn = unsafeBitCast(origIMP, to: OrigFn.self)

        let block: @convention(block) (AnyObject, AnyObject?) -> Void = { btn, colorArg in
            let themed: AnyObject?
            if let col = colorArg as? UIColor {
                if isGreenish(col) {
                    themed = cyanAccent
                } else if isDarkNeutral(col) != .none {
                    themed = indigoAccent
                } else {
                    themed = cyanAccent
                }
            } else {
                themed = colorArg
            }
            origFn(btn, sel, themed)
            if let uiBtn = btn as? UIButton, Thread.isMainThread {
                MainActor.assumeIsolated {
                    styleNavButton(uiBtn, updateTextAndTint: true)
                }
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleNavLayoutSubviews(cls: AnyClass) {
        let sel = NSSelectorFromString("layoutSubviews")
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let origIMP = method_getImplementation(method)
        typealias OrigFn = @convention(c) (AnyObject, Selector) -> Void
        let origFn = unsafeBitCast(origIMP, to: OrigFn.self)

        let block: @convention(block) (AnyObject) -> Void = { instance in
            origFn(instance, sel)
            if let btn = instance as? UIButton, Thread.isMainThread {
                MainActor.assumeIsolated {
                    // Only mutate CALayer/background inside layoutSubviews; avoid setTitleColor/tintColor relayout loops.
                    styleNavButton(btn, updateTextAndTint: false)
                }
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleCaptureHostOnMac(cls: AnyClass) {
        let sel = NSSelectorFromString("applyProtection:")
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let origIMP = method_getImplementation(method)
        typealias OrigFn = @convention(c) (AnyObject, Selector, Bool) -> Bool
        let origFn = unsafeBitCast(origIMP, to: OrigFn.self)

        let block: @convention(block) (AnyObject, Bool) -> Bool = { instance, _ in
            return origFn(instance, sel, false)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    // MARK: - Theme + AutoEquipment UI Injection

    private static func syncFullSlotRowOnly(in menuVC: UIViewController) {
        guard menuVC.isViewLoaded, let panel = optionalView(menuVC, key: "panel") else { return }
        if let row = findView(in: panel, accessibilityIdentifier: fullSlotTileID) as? KTOptionRow {
            row.syncState(isFullSlotEnabled())
        }
        if let row = findView(in: panel, accessibilityIdentifier: antiHistoryTileID) as? KTOptionRow {
            row.syncState(isFix3yEnabled())
        }
    }

    static func applyTheme(to menuVC: UIViewController) {
        guard !isApplying, menuVC.isViewLoaded else { return }
        isApplying = true
        hasAppliedTheme = true
        defer { isApplying = false }

        let syncNative = !didSyncNativeDefaults
        didSyncNativeDefaults = true
        ensureFullSlotDefault(applyToNative: syncNative)
        ensureFix3yDefault(applyToNative: syncNative)

        if #available(iOS 14.0, *), ProcessInfo.processInfo.isiOSAppOnMac,
           let hostClass: AnyClass = objc_getClass("TDCaptureHost") as? AnyClass {
            var cursor: UIView? = menuVC.view.superview
            while let current = cursor {
                if current.isKind(of: hostClass) {
                    let protSel = NSSelectorFromString("protectionEnabled")
                    let applySel = NSSelectorFromString("applyProtection:")
                    if current.responds(to: protSel),
                       (current.value(forKey: "protectionEnabled") as? Bool) == true,
                       current.responds(to: applySel),
                       let method = class_getInstanceMethod(hostClass, applySel) {
                        typealias ApplyFn = @convention(c) (AnyObject, Selector, Bool) -> Bool
                        let fn = unsafeBitCast(method_getImplementation(method), to: ApplyFn.self)
                        _ = fn(current, applySel, false)
                    }
                    break
                }
                cursor = current.superview
            }
        }

        let panel = optionalView(menuVC, key: "panel")
        if let panel {
            panel.backgroundColor = panelBg
            panel.layer.cornerRadius = max(panel.layer.cornerRadius, 18)
            panel.layer.borderWidth = 1.4
            panel.layer.borderColor = cyanAccent.withAlphaComponent(0.65).cgColor
            installTopGlow(in: panel)
            rethemeSubtree(panel, insidePanel: true)
            installEquipmentEnhancements(in: panel, menuVC: menuVC)
            installModSkinEnhancements(in: panel, menuVC: menuVC)
        }

        if let navScroll = optionalView(menuVC, key: "navScroll") {
            navScroll.backgroundColor = sidebarBg
            navScroll.layer.cornerRadius = 12
            navScroll.layer.borderWidth = 0.8
            navScroll.layer.borderColor = borderStroke.withAlphaComponent(0.65).cgColor
        }
        if let scroll = optionalView(menuVC, key: "scroll") {
            scroll.backgroundColor = .clear
        }
        if let pageContent = optionalView(menuVC, key: "pageContent") {
            pageContent.backgroundColor = .clear
        }
        if let headerRule = optionalView(menuVC, key: "headerRule") {
            headerRule.backgroundColor = ruleStroke
        }
        if let sidebarRule = optionalView(menuVC, key: "sidebarRule") {
            sidebarRule.backgroundColor = ruleStroke
        }
        if let heading = optionalView(menuVC, key: "heading") as? UILabel {
            heading.textColor = UIColor(red: 0.91, green: 0.97, blue: 1.0, alpha: 1.0)
        }
        if let statusLabel = optionalView(menuVC, key: "statusLabel") as? UILabel {
            statusLabel.textColor = cyanAccent
        }
        if let fpsLabel = optionalView(menuVC, key: "fpsLabel") as? UILabel {
            fpsLabel.textColor = UIColor(red: 0.58, green: 0.67, blue: 0.82, alpha: 1.0)
        }
        if let closeBtn = optionalView(menuVC, key: "closeButton") as? UIButton {
            closeBtn.backgroundColor = UIColor(red: 0.17, green: 0.09, blue: 0.16, alpha: 0.95)
            closeBtn.layer.cornerRadius = max(closeBtn.layer.cornerRadius, 9)
            closeBtn.layer.borderWidth = 1.0
            closeBtn.layer.borderColor = UIColor(red: 0.96, green: 0.36, blue: 0.48, alpha: 0.65).cgColor
            closeBtn.tintColor = UIColor(red: 0.99, green: 0.55, blue: 0.64, alpha: 1.0)
        }
        if let captureBtn = optionalView(menuVC, key: "captureButton") as? UIButton {
            captureBtn.backgroundColor = UIColor(red: 0.06, green: 0.14, blue: 0.25, alpha: 0.95)
            captureBtn.layer.cornerRadius = max(captureBtn.layer.cornerRadius, 9)
            captureBtn.layer.borderWidth = 1.0
            captureBtn.layer.borderColor = cyanAccent.withAlphaComponent(0.55).cgColor
            captureBtn.tintColor = cyanAccent
        }
        if let fpsControl = optionalView(menuVC, key: "fpsControl") as? UISegmentedControl {
            fpsControl.selectedSegmentTintColor = indigoAccent
            fpsControl.backgroundColor = sidebarBg
            fpsControl.layer.borderWidth = 1.0
            fpsControl.layer.borderColor = borderStroke.cgColor
            fpsControl.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .selected)
            fpsControl.setTitleTextAttributes([.foregroundColor: UIColor(red: 0.68, green: 0.77, blue: 0.90, alpha: 1.0)], for: .normal)
        }
        if let bubble = optionalView(menuVC, key: "bubble") {
            styleBubble(bubble, accent: cyanAccent)
        }
        if let aimBubble = optionalView(menuVC, key: "aimBubble") {
            styleBubble(aimBubble, accent: indigoAccent)
        }
        if let tabs = optionalArray(menuVC, key: "tabs") {
            for item in tabs {
                if let btn = item as? UIButton {
                    styleNavButton(btn, updateTextAndTint: true)
                } else if let v = item as? UIView {
                    rethemeSubtree(v, insidePanel: false)
                }
            }
        }
    }

    private static func installTopGlow(in panel: UIView) {
        let targetFrame = CGRect(x: 18, y: 0, width: max(60, panel.bounds.width - 36), height: 2.5)
        let glow: UIView
        if let existing = panel.subviews.first(where: { $0.accessibilityIdentifier == topGlowID }) {
            glow = existing
        } else {
            glow = UIView(frame: targetFrame)
            glow.accessibilityIdentifier = topGlowID
            glow.isUserInteractionEnabled = false
            glow.autoresizingMask = [.flexibleWidth, .flexibleBottomMargin]
            glow.layer.cornerRadius = 1.25
            panel.addSubview(glow)
        }
        if glow.frame != targetFrame {
            glow.frame = targetFrame
        }
        if glow.backgroundColor != cyanAccent {
            glow.backgroundColor = cyanAccent
        }
    }

    private static func styleNavButton(_ btn: UIButton, updateTextAndTint: Bool) {
        let isSelected = btn.isSelected
        let targetCorner: CGFloat = 10
        if btn.layer.cornerRadius < targetCorner {
            btn.layer.cornerRadius = targetCorner
        }
        let targetBg = isSelected
            ? UIColor(red: 0.094, green: 0.165, blue: 0.341, alpha: 0.96)
            : UIColor(red: 0.051, green: 0.075, blue: 0.161, alpha: 0.78)
        let targetBorder = isSelected
            ? cyanAccent.withAlphaComponent(0.75).cgColor
            : borderStroke.withAlphaComponent(0.45).cgColor
        let targetBorderWidth: CGFloat = isSelected ? 1.15 : 0.75

        if btn.backgroundColor != targetBg {
            btn.backgroundColor = targetBg
        }
        if btn.layer.borderWidth != targetBorderWidth {
            btn.layer.borderWidth = targetBorderWidth
        }
        if btn.layer.borderColor != targetBorder {
            btn.layer.borderColor = targetBorder
        }
        guard updateTextAndTint else { return }
        let targetTint = isSelected
            ? cyanAccent
            : UIColor(red: 0.58, green: 0.67, blue: 0.82, alpha: 1.0)
        if btn.tintColor != targetTint {
            btn.tintColor = targetTint
        }
        let titleColor = isSelected
            ? UIColor(red: 0.90, green: 0.97, blue: 1.0, alpha: 1.0)
            : UIColor(red: 0.65, green: 0.73, blue: 0.87, alpha: 1.0)
        if btn.titleColor(for: .normal) != titleColor {
            btn.setTitleColor(titleColor, for: .normal)
        }
    }

    private static func installEquipmentEnhancements(in panel: UIView, menuVC: UIViewController) {
        var foundTiles: [UIView] = []
        collectViews(in: panel, matchingID: equipTileID, into: &foundTiles)
        guard !foundTiles.isEmpty else { return }

        let tiles = foundTiles.sorted { $0.tag < $1.tag }
        guard let container = tiles[0].superview else { return }

        let existingRow = container.subviews.first { $0.accessibilityIdentifier == fullSlotTileID } as? KTOptionRow
        if let existingRow {
            existingRow.syncState(isFullSlotEnabled())
        } else {
            let minY = tiles.map(\.frame.minY).min() ?? 0
            let minX = tiles.map(\.frame.minX).min() ?? 12
            let maxX = tiles.map(\.frame.maxX).max() ?? max(220, container.bounds.width - 12)
            let rowH: CGFloat = 38.0
            let shiftY: CGFloat = 46.0

            // Update helper note text above the grid if present
            for sub in container.subviews {
                if let lbl = sub as? UILabel,
                   let txt = lbl.text,
                   (txt.contains("đổi thứ tự") || txt.contains("Giữ để")) {
                    lbl.text = "Chạm: chọn đồ • Kéo thả (hoặc giữ 0.28s): đổi thứ tự"
                }
            }

            // Shift grid tiles and anything below down once to make room for the checkbox option
            for sub in container.subviews {
                if sub.frame.minY >= minY - 1.0 {
                    sub.frame.origin.y += shiftY
                }
            }
            if let scroll = container as? UIScrollView {
                var sz = scroll.contentSize
                sz.height += shiftY
                scroll.contentSize = sz
            }

            let row = KTOptionRow(
                frame: CGRect(x: minX, y: minY, width: max(120, maxX - minX), height: rowH),
                title: "Chỉ đổi khi full đồ",
                subtitle: "Đủ 6 ô mới bán & đổi",
                onBadge: "FULL 6 Ô",
                offBadge: "MỌI LÚC"
            )
            row.accessibilityIdentifier = fullSlotTileID
            row.autoresizingMask = [.flexibleWidth]
            row.syncState(isFullSlotEnabled())
            row.onToggle = { newVal in
                setFullSlotEnabled(newVal)
            }
            container.addSubview(row)
        }

        // Set up or refresh drag-and-drop coordinator for the 8 equipment tiles
        let coord: KTEquipDragCoordinator
        if let existing = objc_getAssociatedObject(container, &coordAssocKey) as? KTEquipDragCoordinator {
            coord = existing
        } else {
            coord = KTEquipDragCoordinator()
            objc_setAssociatedObject(container, &coordAssocKey, coord, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        coord.menuVC = menuVC
        coord.container = container
        coord.configureTiles(tiles)
    }

    private static func installModSkinEnhancements(in panel: UIView, menuVC: UIViewController) {
        let tabSel = NSSelectorFromString("tabIndex")
        guard menuVC.responds(to: tabSel),
              (menuVC.value(forKey: "tabIndex") as? NSNumber)?.intValue == 2 else { return }

        guard let scroll = optionalView(menuVC, key: "scroll") as? UIScrollView else { return }
        let pageContent = optionalView(menuVC, key: "pageContent") ?? scroll
        guard !pageContent.subviews.isEmpty, pageContent.bounds.width > 80 else { return }

        if let existing = pageContent.subviews.first(where: { $0.accessibilityIdentifier == antiHistoryTileID }) as? KTOptionRow {
            existing.syncState(isFix3yEnabled())
            return
        }

        let minY = max(4.0, pageContent.subviews.map(\.frame.minY).min() ?? 6.0)
        let rowH: CGFloat = 38.0
        let shiftY: CGFloat = 46.0

        for sub in pageContent.subviews {
            sub.frame.origin.y += shiftY
        }
        if pageContent !== scroll {
            var pf = pageContent.frame
            pf.size.height += shiftY
            pageContent.frame = pf
        }
        var sz = scroll.contentSize
        sz.height += shiftY
        scroll.contentSize = sz

        let row = KTOptionRow(
            frame: CGRect(x: 10, y: minY, width: max(180, pageContent.bounds.width - 20), height: rowH),
            title: "Ẩn Skin Mod LSĐ (Fix3Y)",
            subtitle: "Chống lộ skin mod lịch sử đấu & văng sảnh",
            onBadge: "AN TOÀN",
            offBadge: "TẮT"
        )
        row.accessibilityIdentifier = antiHistoryTileID
        row.autoresizingMask = [.flexibleWidth]
        row.syncState(isFix3yEnabled())
        row.onToggle = { newVal in
            setFix3yEnabled(newVal)
        }
        pageContent.addSubview(row)
    }

    private static func styleBubble(_ view: UIView, accent: UIColor) {
        view.backgroundColor = sidebarBg
        view.layer.borderWidth = 1.8
        view.layer.borderColor = accent.withAlphaComponent(0.92).cgColor
        view.layer.shadowColor = accent.cgColor
        view.layer.shadowRadius = 8.0
        view.layer.shadowOpacity = 0.55
        view.layer.shadowOffset = .zero
        if let btn = view as? UIButton {
            btn.tintColor = accent
            btn.setTitleColor(UIColor(red: 0.90, green: 0.97, blue: 1.0, alpha: 1.0), for: .normal)
        }
        rethemeSubtree(view, insidePanel: false)
    }

    private static func rethemeSubtree(_ view: UIView, insidePanel: Bool) {
        if view.accessibilityIdentifier == fullSlotTileID ||
            view.accessibilityIdentifier == antiHistoryTileID ||
            view.accessibilityIdentifier == dragHandleID ||
            view.accessibilityIdentifier == topGlowID {
            return
        }
        rethemeSingleView(view, insidePanel: insidePanel)
        for sub in view.subviews {
            rethemeSubtree(sub, insidePanel: insidePanel)
        }
    }

    private static func rethemeSingleView(_ view: UIView, insidePanel: Bool) {
        if view.accessibilityIdentifier == fullSlotTileID ||
            view.accessibilityIdentifier == antiHistoryTileID ||
            view.accessibilityIdentifier == dragHandleID ||
            view.accessibilityIdentifier == topGlowID {
            return
        }
        if let sw = view as? UISwitch {
            sw.onTintColor = cyanAccent
            sw.tintColor = borderStroke
            sw.thumbTintColor = .white
        } else if let slider = view as? UISlider {
            slider.minimumTrackTintColor = cyanAccent
            slider.maximumTrackTintColor = borderStroke
            slider.thumbTintColor = .white
        } else if let seg = view as? UISegmentedControl {
            seg.selectedSegmentTintColor = indigoAccent
            seg.backgroundColor = sidebarBg
            seg.layer.borderWidth = 1.0
            seg.layer.borderColor = borderStroke.cgColor
            seg.setTitleTextAttributes([.foregroundColor: UIColor.white], for: .selected)
            seg.setTitleTextAttributes([.foregroundColor: UIColor(red: 0.68, green: 0.77, blue: 0.90, alpha: 1.0)], for: .normal)
        } else if let img = view as? UIImageView {
            if let tc = img.tintColor, isGreenish(tc) {
                img.tintColor = cyanAccent
            }
        } else if let lbl = view as? UILabel {
            if let col = lbl.textColor {
                if isGreenish(col) {
                    lbl.textColor = cyanAccent
                } else if isMutedOrDarkText(col) {
                    lbl.textColor = UIColor(red: 0.86, green: 0.92, blue: 0.99, alpha: 1.0)
                }
            }
        } else if let blur = view as? UIVisualEffectView {
            if objc_getAssociatedObject(blur, &styledBlurAssocKey) == nil {
                objc_setAssociatedObject(blur, &styledBlurAssocKey, true as NSNumber, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
                blur.effect = UIBlurEffect(style: .dark)
            }
            blur.contentView.backgroundColor = cardBg.withAlphaComponent(0.72)
        }

        if let bg = view.backgroundColor {
            if isGreenish(bg) {
                view.backgroundColor = (view is UIButton) ? indigoAccent : cyanAccent
            } else if insidePanel {
                switch isDarkNeutral(bg) {
                case .deep:
                    view.backgroundColor = sidebarBg
                case .card:
                    view.backgroundColor = cardBg
                    if view.layer.cornerRadius >= 6 {
                        view.layer.cornerRadius = max(view.layer.cornerRadius, 10)
                        view.layer.borderWidth = max(view.layer.borderWidth, 0.9)
                        view.layer.borderColor = borderStroke.withAlphaComponent(0.85).cgColor
                    }
                case .none:
                    break
                }
            }
        }

        if let tc = view.tintColor, isGreenish(tc) {
            view.tintColor = cyanAccent
        }

        rethemeLayer(view.layer)
    }

    private static func rethemeLayer(_ layer: CALayer) {
        if let cgBg = layer.backgroundColor, isGreenish(UIColor(cgColor: cgBg)) {
            layer.backgroundColor = cyanAccent.cgColor
        }
        if let cgBorder = layer.borderColor, isGreenish(UIColor(cgColor: cgBorder)) {
            layer.borderColor = cyanAccent.withAlphaComponent(0.80).cgColor
        }
        if let shape = layer as? CAShapeLayer {
            if let fill = shape.fillColor, isGreenish(UIColor(cgColor: fill)) {
                shape.fillColor = cyanAccent.cgColor
            }
            if let stroke = shape.strokeColor, isGreenish(UIColor(cgColor: stroke)) {
                shape.strokeColor = cyanAccent.cgColor
            }
        }
        if let sublayers = layer.sublayers {
            for sub in sublayers {
                rethemeLayer(sub)
            }
        }
    }

    private enum NeutralTone {
        case none
        case deep
        case card
    }

    private static func resolveRGBA(_ color: UIColor) -> (CGFloat, CGFloat, CGFloat, CGFloat)? {
        let resolved: UIColor
        if #available(iOS 13.0, *) {
            resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        } else {
            resolved = color
        }
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return (r, g, b, a)
        }
        var w: CGFloat = 0
        if resolved.getWhite(&w, alpha: &a) {
            return (w, w, w, a)
        }
        return nil
    }

    private static func isDarkNeutral(_ color: UIColor) -> NeutralTone {
        guard let (r, g, b, a) = resolveRGBA(color), a > 0.25 else {
            return .none
        }
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        // Skip clearly saturated bright hues; capture grays, charcoals, and dark slates
        guard maxC < 0.36, (maxC - minC) < 0.16 else {
            return .none
        }
        return maxC < 0.12 ? .deep : .card
    }

    private static func isMutedOrDarkText(_ color: UIColor) -> Bool {
        guard let (r, g, b, a) = resolveRGBA(color), a > 0.5 else {
            return false
        }
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        return maxC < 0.55 && (maxC - minC) < 0.10
    }

    private static func isGreenish(_ color: UIColor) -> Bool {
        guard let (r, g, b, a) = resolveRGBA(color), a > 0.15 else {
            return false
        }
        return g > 0.32 && (g - r) > 0.10 && (g - b) > 0.06
    }

    private static func collectViews(in root: UIView, matchingID id: String, into result: inout [UIView]) {
        if root.accessibilityIdentifier == id {
            result.append(root)
        }
        for sub in root.subviews {
            collectViews(in: sub, matchingID: id, into: &result)
        }
    }

    private static func findView(in root: UIView, accessibilityIdentifier id: String) -> UIView? {
        if root.accessibilityIdentifier == id { return root }
        for sub in root.subviews {
            if let hit = findView(in: sub, accessibilityIdentifier: id) { return hit }
        }
        return nil
    }

    private static func optionalView(_ obj: NSObject, key: String) -> UIView? {
        let sel = NSSelectorFromString(key)
        guard obj.responds(to: sel) else { return nil }
        return obj.value(forKey: key) as? UIView
    }

    private static func optionalArray(_ obj: NSObject, key: String) -> [Any]? {
        let sel = NSSelectorFromString(key)
        guard obj.responds(to: sel) else { return nil }
        return obj.value(forKey: key) as? [Any]
    }
}

/// Interactive checkbox row injected into TDMenuController tabs (e.g. Full-Slot Swap, Anti-History ModSkin).
@MainActor
private final class KTOptionRow: UIView {
    var onToggle: ((Bool) -> Void)?
    private var checked = true
    private let onBadgeText: String
    private let offBadgeText: String

    private let checkBox = UIView()
    private let checkIcon = UIImageView()
    private let titleLbl = UILabel()
    private let subLbl = UILabel()
    private let badgeLbl = UILabel()

    init(frame: CGRect, title: String, subtitle: String, onBadge: String, offBadge: String) {
        self.onBadgeText = onBadge
        self.offBadgeText = offBadge
        super.init(frame: frame)
        titleLbl.text = title
        subLbl.text = subtitle
        setup()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setup() {
        backgroundColor = UIColor(red: 0.086, green: 0.118, blue: 0.220, alpha: 0.96)
        layer.cornerRadius = 10
        layer.borderWidth = 1.0
        layer.borderColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.55).cgColor
        isUserInteractionEnabled = true

        checkBox.layer.cornerRadius = 5
        checkBox.layer.borderWidth = 1.4
        addSubview(checkBox)

        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
            checkIcon.image = UIImage(systemName: "checkmark", withConfiguration: cfg)
        }
        checkIcon.contentMode = .scaleAspectFit
        checkIcon.tintColor = UIColor(red: 0.043, green: 0.063, blue: 0.125, alpha: 1.0)
        checkBox.addSubview(checkIcon)

        titleLbl.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLbl.textColor = .white
        addSubview(titleLbl)

        subLbl.font = .systemFont(ofSize: 10, weight: .regular)
        subLbl.textColor = UIColor(red: 0.580, green: 0.639, blue: 0.722, alpha: 1.0)
        addSubview(subLbl)

        badgeLbl.font = .systemFont(ofSize: 10, weight: .bold)
        badgeLbl.textAlignment = .center
        badgeLbl.layer.cornerRadius = 6
        badgeLbl.layer.masksToBounds = true
        addSubview(badgeLbl)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        addGestureRecognizer(tap)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height
        let w = bounds.width
        checkBox.frame = CGRect(x: 10, y: (h - 20) * 0.5, width: 20, height: 20)
        checkIcon.frame = checkBox.bounds.insetBy(dx: 3, dy: 3)

        let badgeW: CGFloat = 62
        badgeLbl.frame = CGRect(x: w - badgeW - 10, y: (h - 20) * 0.5, width: badgeW, height: 20)

        let textX: CGFloat = 38
        let textW = max(60, w - textX - badgeW - 16)
        titleLbl.frame = CGRect(x: textX, y: 4, width: textW, height: 15)
        subLbl.frame = CGRect(x: textX, y: 20, width: textW, height: 13)
    }

    func syncState(_ value: Bool) {
        checked = value
        let cyan = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0)
        let darkBg = UIColor(red: 0.043, green: 0.063, blue: 0.125, alpha: 1.0)
        let border = UIColor(red: 0.165, green: 0.216, blue: 0.369, alpha: 1.0)

        checkIcon.isHidden = !checked
        if checked {
            checkBox.backgroundColor = cyan
            checkBox.layer.borderColor = cyan.cgColor
            layer.borderColor = cyan.withAlphaComponent(0.65).cgColor
            badgeLbl.text = onBadgeText
            badgeLbl.textColor = darkBg
            badgeLbl.backgroundColor = cyan
        } else {
            checkBox.backgroundColor = darkBg
            checkBox.layer.borderColor = UIColor(red: 0.45, green: 0.52, blue: 0.65, alpha: 1.0).cgColor
            layer.borderColor = border.cgColor
            badgeLbl.text = offBadgeText
            badgeLbl.textColor = UIColor(red: 0.65, green: 0.72, blue: 0.85, alpha: 1.0)
            badgeLbl.backgroundColor = UIColor(red: 0.14, green: 0.18, blue: 0.30, alpha: 1.0)
        }
    }

    @objc private func handleTap() {
        let next = !checked
        syncState(next)
        onToggle?(next)
    }
}

private final class KTEquipLongPressGestureRecognizer: UILongPressGestureRecognizer {}

/// Manages drag-and-drop reordering across the 8 equipment tiles inside TDMenuController.
@MainActor
private final class KTEquipDragCoordinator: NSObject {
    weak var menuVC: UIViewController?
    weak var container: UIView?

    private var tiles: [UIView] = []
    private var slotFrames: [CGRect] = []
    private var isDragging = false
    private var fromIndex = 0
    private var targetIndex = 0
    private var grabOffset: CGPoint = .zero
    private var floatingView: UIView?
    private var placeholderView: UIView?
    private var activeTile: UIView?

    func configureTiles(_ orderedTiles: [UIView]) {
        // Ensure any stale mid-drag state is cleaned up when tiles are rebuilt
        if isDragging {
            isDragging = false
            floatingView?.removeFromSuperview()
            placeholderView?.removeFromSuperview()
            activeTile?.alpha = 1.0
            floatingView = nil
            placeholderView = nil
            activeTile = nil
        }
        if let scroll = container as? UIScrollView, !scroll.isScrollEnabled {
            scroll.isScrollEnabled = true
        }

        tiles = orderedTiles
        slotFrames = orderedTiles.map(\.frame)

        for tile in orderedTiles {
            // Remove KTAOV's legacy UILongPressGestureRecognizer ("Chuyển đồ đến vị trí") once, keep ours intact
            var hasOwnLongPress = false
            if let existing = tile.gestureRecognizers {
                for gr in existing {
                    if gr is KTEquipLongPressGestureRecognizer {
                        hasOwnLongPress = true
                    } else if gr is UILongPressGestureRecognizer && gr.view === tile {
                        tile.removeGestureRecognizer(gr)
                    }
                }
            }

            if !hasOwnLongPress {
                let lp = KTEquipLongPressGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
                lp.minimumPressDuration = 0.28
                lp.allowableMovement = 24
                tile.addGestureRecognizer(lp)
            }

            // Also attach a crisp top-right drag handle ("≡") with 0s-delay UIPanGestureRecognizer
            if tile.subviews.first(where: { $0.accessibilityIdentifier == TDMenuThemeStyler.dragHandleID }) == nil {
                let handle = UIView(frame: CGRect(x: max(0, tile.bounds.width - 24), y: 3, width: 21, height: 18))
                handle.accessibilityIdentifier = TDMenuThemeStyler.dragHandleID
                handle.backgroundColor = UIColor(red: 0.055, green: 0.085, blue: 0.18, alpha: 0.85)
                handle.layer.cornerRadius = 5
                handle.layer.borderWidth = 0.75
                handle.layer.borderColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.45).cgColor
                handle.autoresizingMask = [.flexibleLeftMargin, .flexibleBottomMargin]
                handle.isUserInteractionEnabled = true

                if #available(iOS 13.0, *) {
                    let icon = UIImageView(frame: handle.bounds.insetBy(dx: 4, dy: 3))
                    let cfg = UIImage.SymbolConfiguration(pointSize: 9, weight: .bold)
                    icon.image = UIImage(systemName: "line.3.horizontal", withConfiguration: cfg)
                    icon.contentMode = .scaleAspectFit
                    icon.tintColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.92)
                    handle.addSubview(icon)
                }

                let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
                handle.addGestureRecognizer(pan)
                tile.addSubview(handle)
            }
        }
    }

    @objc func handleDrag(_ gr: UIGestureRecognizer) {
        guard let container, tiles.count >= 2, slotFrames.count == tiles.count else { return }

        let sourceTile: UIView?
        if gr.view?.accessibilityIdentifier == TDMenuThemeStyler.dragHandleID {
            sourceTile = gr.view?.superview
        } else {
            sourceTile = gr.view
        }
        guard let tile = sourceTile, let idx = tiles.firstIndex(where: { $0 === tile }) else { return }

        let pt = gr.location(in: container)

        switch gr.state {
        case .began:
            guard !isDragging else { return }
            isDragging = true
            fromIndex = idx
            targetIndex = idx
            activeTile = tile

            if let scroll = container as? UIScrollView {
                scroll.isScrollEnabled = false
            }

            let ph = UIView(frame: slotFrames[idx])
            ph.backgroundColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.10)
            ph.layer.cornerRadius = max(8, tile.layer.cornerRadius)
            ph.layer.borderWidth = 1.6
            ph.layer.borderColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.85).cgColor
            container.insertSubview(ph, at: 0)
            placeholderView = ph

            let snap = tile.snapshotView(afterScreenUpdates: false) ?? UIView(frame: tile.frame)
            snap.frame = tile.frame
            snap.layer.cornerRadius = max(8, tile.layer.cornerRadius)
            snap.layer.borderWidth = 2.0
            snap.layer.borderColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0).cgColor
            snap.layer.shadowColor = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0).cgColor
            snap.layer.shadowOpacity = 0.65
            snap.layer.shadowRadius = 10
            snap.layer.shadowOffset = .zero
            container.addSubview(snap)
            floatingView = snap

            grabOffset = CGPoint(x: tile.center.x - pt.x, y: tile.center.y - pt.y)
            tile.alpha = 0.06

            UIView.animate(withDuration: 0.12) {
                snap.transform = CGAffineTransform(scaleX: 1.07, y: 1.07)
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()

        case .changed:
            guard isDragging, let snap = floatingView else { return }
            let center = CGPoint(x: pt.x + grabOffset.x, y: pt.y + grabOffset.y)
            snap.center = center

            var best = targetIndex
            var bestDistSq = CGFloat.greatestFiniteMagnitude
            for (i, f) in slotFrames.enumerated() {
                let dx = center.x - f.midX
                let dy = center.y - f.midY
                let d2 = dx * dx + dy * dy
                if d2 < bestDistSq {
                    bestDistSq = d2
                    best = i
                }
            }

            if best != targetIndex {
                targetIndex = best
                animatePreviewShift(from: fromIndex, to: best)
                UISelectionFeedbackGenerator().selectionChanged()
            }

        case .ended, .cancelled, .failed:
            guard isDragging else { return }
            isDragging = false

            if let scroll = container as? UIScrollView {
                scroll.isScrollEnabled = true
            }

            let commit = (gr.state == .ended) && (targetIndex != fromIndex)
            let finalIdx = (gr.state == .ended) ? targetIndex : fromIndex
            let destFrame = slotFrames[finalIdx]
            let snap = floatingView
            let ph = placeholderView
            let orig = activeTile
            let startFrom = fromIndex
            let vc = menuVC

            floatingView = nil
            placeholderView = nil
            activeTile = nil

            UIView.animate(withDuration: 0.14, delay: 0, options: [.curveEaseOut]) {
                snap?.transform = .identity
                snap?.frame = destFrame
            } completion: { _ in
                snap?.removeFromSuperview()
                ph?.removeFromSuperview()
                orig?.alpha = 1.0
                if commit {
                    TDMenuThemeStyler.reorderEquipment(from: startFrom, to: finalIdx, on: vc, rebuild: true)
                } else {
                    for (i, t) in self.tiles.enumerated() where i < self.slotFrames.count {
                        t.frame = self.slotFrames[i]
                    }
                }
            }

        default:
            break
        }
    }

    private func animatePreviewShift(from oldIdx: Int, to newIdx: Int) {
        UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.placeholderView?.frame = self.slotFrames[newIdx]
            for (i, t) in self.tiles.enumerated() where i != oldIdx && i < self.slotFrames.count {
                let previewSlot: Int
                if oldIdx < newIdx && i > oldIdx && i <= newIdx {
                    previewSlot = i - 1
                } else if oldIdx > newIdx && i >= newIdx && i < oldIdx {
                    previewSlot = i + 1
                } else {
                    previewSlot = i
                }
                t.frame = self.slotFrames[previewSlot]
            }
        }
    }
}
#endif
