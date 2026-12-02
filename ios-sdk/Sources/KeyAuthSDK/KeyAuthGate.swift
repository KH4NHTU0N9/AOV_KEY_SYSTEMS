// ios-sdk/Sources/KeyAuthSDK/KeyAuthGate.swift
import Foundation
import ObjectiveC
#if canImport(UIKit)
import UIKit
#endif

public struct LicenseSessionSnapshot {
    public let key: String
    public let deviceID: String
    public let expiresAt: TimeInterval
    public let issuedAt: TimeInterval
}

/// Runtime gate supporting both legacy MenuLoad swizzling and standalone KTImGuiOverlay boot.
@objc(KeyAuthGate)
public final class KeyAuthGate: NSObject {
    private static let stateLock = NSLock()
    private static var _hookInstalled = false
    private static var authStarted = false
    private static var isAuthorized = false
    private static var isReverifying = false
    private static var watchdogTimer: Timer?
    private static var nextReverifyUptime: TimeInterval = 0
    private static var expiresAtUptime: TimeInterval = 0
    private static var lastServerIssuedAt: TimeInterval = 0
    private static var lastClockRollbackHandled = false
    private static var consecutiveRateLimitCount = 0
    private static var lastAttachAttemptUptime: TimeInterval = 0
    private static weak var authorizedMenuLoad: NSObject?
    private static weak var pendingMenuLoad: NSObject?
    private static var activeClient: LicenseClient?
    private static var activePayload: LicensePayload?

    private static func isHookInstalled() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _hookInstalled
    }

    private static func markHookInstalled() {
        stateLock.lock()
        _hookInstalled = true
        stateLock.unlock()
    }

    /// Returns the currently active verified license snapshot, falling back to Keychain cache if available.
    public static func currentLicenseSnapshot() -> LicenseSessionSnapshot? {
        if let p = activePayload {
            return LicenseSessionSnapshot(
                key: p.key,
                deviceID: p.device_id,
                expiresAt: p.expires_at,
                issuedAt: p.issued_at
            )
        }
        let devID = KeychainStore.getOrCreateDeviceID()
        let savedKey = KeychainStore.savedLicenseKey() ?? ""
        if savedKey.isEmpty && devID.isEmpty {
            return nil
        }
        return LicenseSessionSnapshot(
            key: savedKey,
            deviceID: devID,
            expiresAt: 0,
            issuedAt: 0
        )
    }

    @objc public static func isLicenseAuthorized() -> Bool {
        return isAuthorized
    }

    @objc public static func activeLicenseKey() -> NSString? {
        return (activePayload?.key ?? KeychainStore.savedLicenseKey()) as NSString?
    }

    @objc public static func activeDeviceID() -> NSString? {
        return (activePayload?.device_id ?? KeychainStore.getOrCreateDeviceID()) as NSString?
    }

    @objc public static func activeExpirationUnix() -> Double {
        return activePayload?.expires_at ?? 0.0
    }

    internal static func setLicenseStateForTesting(authorized: Bool, key: String? = nil, deviceID: String? = nil, expiresAt: Double = 0.0) {
        isAuthorized = authorized
        if authorized, let key, let deviceID {
            activePayload = LicensePayload(
                status: "active",
                key: key,
                device_id: deviceID,
                expires_at: expiresAt,
                issued_at: Date().timeIntervalSince1970,
                nonce: "test"
            )
        } else {
            activePayload = nil
        }
    }
    #if canImport(UIKit)
    @MainActor private static var overlayBridgeHandler: ((UIWindow, LicensePayload, URL, String, String?) -> Void)?

    @MainActor
    public static func registerOverlayPresenter(
        _ handler: @escaping (UIWindow, LicensePayload, URL, String, String?) -> Void
    ) {
        overlayBridgeHandler = handler
    }
    #endif

    @objc public static func installHook() {
        #if canImport(UIKit)
        KTTelemetryShield.installIfNeeded()
        stateLock.lock()
        if _hookInstalled {
            stateLock.unlock()
            return
        }
        if attemptSwizzle() {
            _hookInstalled = true
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        // Schedule UIApplication observer and standalone fallback on the main actor.
        DispatchQueue.main.async {
            setupStandaloneFallback()
        }
        #endif
    }

    #if canImport(UIKit)
    @MainActor
    private static func setupStandaloneFallback() {
        guard !isHookInstalled() else { return }
        stateLock.lock()
        if !_hookInstalled && attemptSwizzle() {
            _hookInstalled = true
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            DispatchQueue.main.async {
                if !isHookInstalled() {
                    stateLock.lock()
                    let installedNow = !_hookInstalled && attemptSwizzle()
                    if installedNow { _hookInstalled = true }
                    stateLock.unlock()
                    if installedNow { return }
                }
                if !isHookInstalled() && !authStarted {
                    startStandaloneAuth()
                }
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            if !isHookInstalled() {
                stateLock.lock()
                let installedNow = !_hookInstalled && attemptSwizzle()
                if installedNow { _hookInstalled = true }
                stateLock.unlock()
                if installedNow { return }
            }
            if !isHookInstalled() && !authStarted {
                startStandaloneAuth()
            }
        }
    }

    private static func attemptSwizzle() -> Bool {
        guard let menuClass: AnyClass = objc_getClass("MenuLoad") as? AnyClass else {
            return false
        }
        let targetSel = NSSelectorFromString("checkAndExecutePaidBlock")
        guard let method = class_getInstanceMethod(menuClass, targetSel) else {
            return false
        }

        let block: @convention(block) (AnyObject) -> Void = { menuLoadInstance in
            DispatchQueue.main.async {
                TDMenuThemeStyler.installIfNeeded()
                presentAuthAndUnlock(menuLoadInstance: menuLoadInstance)
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
        return true
    }

    @MainActor
    private static func startStandaloneAuth() {
        markHookInstalled()
        presentAuthAndUnlock(menuLoadInstance: nil)
    }

    @MainActor
    private static func presentAuthAndUnlock(menuLoadInstance: AnyObject?) {
        if isAuthorized {
            if let obj = menuLoadInstance as? NSObject, authorizedMenuLoad == nil {
                authorizedMenuLoad = obj
                TDMenuThemeStyler.installIfNeeded()
                attachMenu(menuLoadObj: obj)
                TDMenuThemeStyler.applyToSharedTDMenu()
            }
            return
        }
        if authStarted {
            if let obj = menuLoadInstance as? NSObject, pendingMenuLoad == nil {
                pendingMenuLoad = obj
            }
            return
        }
        authStarted = true
        if let obj = menuLoadInstance as? NSObject, pendingMenuLoad == nil {
            pendingMenuLoad = obj
        }

        let bundle = Bundle(for: KeyAuthGate.self)
        let info = bundle.infoDictionary ?? [:]

        guard let serverStr = info["KeyAuthServerURL"] as? String,
              let serverURL = URL(string: serverStr),
              let pubKey = info["KeyAuthPublicKey"] as? String,
              !pubKey.isEmpty else {
            NSLog("[KeyAuthGate] Missing KeyAuthServerURL or KeyAuthPublicKey in Info.plist")
            authStarted = false
            return
        }

        let title = (info["KeyAuthTitle"] as? String) ?? "KT AOV"
        let subtitle = (info["KeyAuthSubtitle"] as? String) ?? "Enter your activation key"
        let getKeyRaw = info["KeyAuthGetKeyURL"] as? String

        guard let window = findKeyWindow(), window.rootViewController != nil else {
            let deferredMenuLoad = (menuLoadInstance as? NSObject) ?? pendingMenuLoad
            authStarted = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                presentAuthAndUnlock(menuLoadInstance: deferredMenuLoad)
            }
            return
        }

        let client = LicenseClient(baseURL: serverURL, publicKeyBase64: pubKey)
        activeClient = client
        client.bootstrap(
            in: window,
            title: title,
            subtitle: subtitle,
            getKeyURLRaw: getKeyRaw,
            onAbort: {
                guard !isAuthorized else { return }
                authStarted = false
                pendingMenuLoad = nil
            }
        ) { payload in
            isAuthorized = true
            activePayload = payload
            NotificationCenter.default.post(
                name: Notification.Name("KTKeyAuthDidAuthorizeNotification"),
                object: nil
            )
            let authUptime = ProcessInfo.processInfo.systemUptime
            consecutiveRateLimitCount = 0
            nextReverifyUptime = authUptime + 45.0
            expiresAtUptime = authUptime + max(0.0, payload.expires_at - payload.issued_at)
            lastServerIssuedAt = max(lastServerIssuedAt, payload.issued_at)
            lastClockRollbackHandled = false
            let effectiveMenuLoad = (menuLoadInstance as? NSObject) ?? pendingMenuLoad
            pendingMenuLoad = nil
            if let obj = effectiveMenuLoad {
                TDMenuThemeStyler.installIfNeeded()
                authorizedMenuLoad = obj
                hideStandaloneOverlay()
                attachMenu(menuLoadObj: obj)
                let activeWin = findKeyWindow() ?? window
                if let tdClass: AnyClass = objc_getClass("TDMenuController") as? AnyClass,
                   let sharedObj = (tdClass as AnyObject).perform(NSSelectorFromString("shared"))?.takeUnretainedValue(),
                   let menuVC = sharedObj as? UIViewController,
                   let activeRoot = activeWin.rootViewController {
                    if menuVC.viewIfLoaded?.window !== activeWin || menuVC.parent !== activeRoot {
                        attachMenu(menuLoadObj: obj, preferredWindow: activeWin)
                    }
                    bringMenuToFrontIfNeeded(menuVC: menuVC, in: activeRoot)
                }
                TDMenuThemeStyler.applyToSharedTDMenu()
            } else if isStandaloneOverlayEnabled() {
                TDMenuThemeStyler.installIfNeeded()
                let activeWindow = findKeyWindow() ?? window
                presentStandaloneOverlay(in: activeWindow, payload: payload, serverURL: serverURL, pubKey: pubKey, getKeyRaw: getKeyRaw)
            } else {
                hideStandaloneOverlay()
            }
            startOverlayWatchdog(serverURL: serverURL, pubKey: pubKey, getKeyRaw: getKeyRaw)
        }
    }

    private static func isStandaloneOverlayEnabled() -> Bool {
        let info = Bundle(for: KeyAuthGate.self).infoDictionary ?? [:]
        return (info["KeyAuthEnableOverlay"] as? Bool) ?? true
    }

    @MainActor
    private static func presentStandaloneOverlay(
        in window: UIWindow,
        payload: LicensePayload,
        serverURL: URL,
        pubKey: String,
        getKeyRaw: String?
    ) {
        if let handler = overlayBridgeHandler {
            handler(window, payload, serverURL, pubKey, getKeyRaw)
            return
        }
        if let overlayCls: AnyClass = NSClassFromString("KTImGuiOverlay") {
            let showSel = NSSelectorFromString("showInWindow:serverURL:licenseKey:deviceID:expiresAt:getKeyURL:")
            if (overlayCls as AnyObject).responds(to: showSel) {
                typealias Fn = @convention(c) (AnyObject, Selector, UIWindow, NSString, NSString, NSString, Double, NSString?) -> Void
                let imp = class_getMethodImplementation(object_getClass(overlayCls), showSel)
                if let imp {
                    let fn = unsafeBitCast(imp, to: Fn.self)
                    let resolvedURL = LicenseClient.normalizeGetKeyURL(getKeyRaw, deviceID: payload.device_id)?.absoluteString as NSString?
                    fn(overlayCls as AnyObject, showSel, window, serverURL.absoluteString as NSString, payload.key as NSString, payload.device_id as NSString, payload.expires_at, resolvedURL)
                }
            }
        }
    }

    @MainActor
    private static func hideStandaloneOverlay() {
        if let overlayCls: AnyClass = NSClassFromString("KTImGuiOverlay") {
            let hideSel = NSSelectorFromString("hide")
            if (overlayCls as AnyObject).responds(to: hideSel) {
                _ = (overlayCls as AnyObject).perform(hideSel)
            }
        }
    }

    @MainActor
    private static func attachMenu(menuLoadObj: NSObject, preferredWindow: UIWindow? = nil) {
        lastAttachAttemptUptime = ProcessInfo.processInfo.systemUptime
        if let preferredWindow,
           preferredWindow.rootViewController != nil,
           let tdClass: AnyClass = objc_getClass("TDMenuController") as? AnyClass {
            let sharedSel = NSSelectorFromString("shared")
            let installSel = NSSelectorFromString("installInWindow:")
            if (tdClass as AnyObject).responds(to: sharedSel),
               let sharedObj = (tdClass as AnyObject).perform(sharedSel)?.takeUnretainedValue() as? NSObject,
               sharedObj.responds(to: installSel) {
                _ = sharedObj.perform(installSel, with: preferredWindow)
                return
            }
        }
        let initSel = NSSelectorFromString("initTapGes")
        if menuLoadObj.responds(to: initSel) {
            _ = menuLoadObj.perform(initSel)
        }
    }

    @MainActor
    private static func ensureInteractive(_ target: UIView) {
        if target.isHidden { target.isHidden = false }
        if target.alpha < 1.0 { target.alpha = 1.0 }
        if !target.isUserInteractionEnabled { target.isUserInteractionEnabled = true }
    }

    @MainActor
    private static func bringMenuToFrontIfNeeded(menuVC: UIViewController, in activeRoot: UIViewController) {
        guard let view = menuVC.viewIfLoaded else { return }
        let activeWindow = activeRoot.view.window
        var topHost = view
        while let parent = topHost.superview, parent !== activeRoot.view, parent !== activeWindow {
            ensureInteractive(parent)
            topHost = parent
        }
        let hostParent = topHost.superview
        if hostParent === activeRoot.view || hostParent === activeWindow {
            if let hostContainer = hostParent,
               !hostContainer.bounds.isEmpty,
               topHost.frame != hostContainer.bounds {
                topHost.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                topHost.frame = hostContainer.bounds
            }
            if let viewParent = view.superview,
               viewParent !== hostParent,
               !viewParent.bounds.isEmpty,
               view.frame != viewParent.bounds {
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.frame = viewParent.bounds
            }
            ensureInteractive(topHost)
            ensureInteractive(view)

            if activeRoot.presentedViewController == nil,
               let hostContainer = hostParent,
               hostContainer.subviews.last !== topHost {
                hostContainer.bringSubviewToFront(topHost)
            }
        }
        if activeRoot.presentedViewController == nil,
           let activeWindow,
           activeRoot.view.superview === activeWindow,
           let rootIdx = activeWindow.subviews.firstIndex(where: { $0 === activeRoot.view }),
           rootIdx < activeWindow.subviews.count - 1 {
            let above = activeWindow.subviews[(rootIdx + 1)...]
            let hasTransition = above.contains { NSStringFromClass(type(of: $0)).contains("Transition") }
            if !hasTransition {
                activeWindow.bringSubviewToFront(activeRoot.view)
            }
        }
        if menuVC.responds(to: NSSelectorFromString("panel")),
           menuVC.responds(to: NSSelectorFromString("bubble")),
           let panel = menuVC.value(forKey: "panel") as? UIView,
           let bubble = menuVC.value(forKey: "bubble") as? UIView {
            if panel.isHidden {
                if bubble.isHidden { bubble.isHidden = false }
                if bubble.alpha < 0.1 { bubble.alpha = 1.0 }
                if !bubble.isUserInteractionEnabled { bubble.isUserInteractionEnabled = true }
                if view.bounds.width > 40, view.bounds.height > 40 {
                    let safeArea = view.bounds.insetBy(
                        dx: max(12, bubble.bounds.width * 0.5),
                        dy: max(12, bubble.bounds.height * 0.5)
                    )
                    if safeArea.width > 0, safeArea.height > 0, !safeArea.contains(bubble.center) {
                        bubble.center = CGPoint(
                            x: min(max(bubble.center.x, safeArea.minX), safeArea.maxX),
                            y: min(max(bubble.center.y, safeArea.minY), safeArea.maxY)
                        )
                    }
                }
            } else if !panel.isUserInteractionEnabled {
                panel.isUserInteractionEnabled = true
            }
        }
    }

    /// Re-attaches overlay across logout/login and enforces server/expiry re-checks.
    @MainActor
    private static func startOverlayWatchdog(serverURL: URL, pubKey: String, getKeyRaw: String?) {
        guard watchdogTimer == nil else { return }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            DispatchQueue.main.async {
                tickOverlayWatchdog(serverURL: serverURL, pubKey: pubKey, getKeyRaw: getKeyRaw)
            }
        }
    }

    @MainActor
    private static func tickOverlayWatchdog(serverURL: URL, pubKey: String, getKeyRaw: String?) {
        guard isAuthorized, let payload = activePayload else { return }
        let uptime = ProcessInfo.processInfo.systemUptime
        let wallNow = Date().timeIntervalSince1970
        let clockRolledBack = lastServerIssuedAt > 0 && wallNow < (lastServerIssuedAt - 300.0)
        if !clockRolledBack {
            lastClockRollbackHandled = false
        }
        let monotonicExpired = expiresAtUptime > 0 && uptime >= expiresAtUptime
        let wallExpired = wallNow >= payload.expires_at
        let rollbackCheckDue = clockRolledBack && (!lastClockRollbackHandled || uptime >= nextReverifyUptime)
        if !isReverifying, let client = activeClient,
           (rollbackCheckDue || wallExpired || monotonicExpired || uptime >= nextReverifyUptime) {
            isReverifying = true
            if clockRolledBack {
                lastClockRollbackHandled = true
            }
            nextReverifyUptime = uptime + 45.0
            client.verify(key: payload.key, deviceID: payload.device_id) { res in
                DispatchQueue.main.async {
                    isReverifying = false
                    let doneUptime = ProcessInfo.processInfo.systemUptime
                    switch res {
                    case .success(let refreshed):
                        activePayload = refreshed
                        consecutiveRateLimitCount = 0
                        lastServerIssuedAt = max(lastServerIssuedAt, refreshed.issued_at)
                        expiresAtUptime = doneUptime + max(0.0, refreshed.expires_at - refreshed.issued_at)
                        nextReverifyUptime = doneUptime + 45.0
                    case .failure(let err):
                        switch err {
                        case .networkError:
                            // Keep alive briefly on transient offline drops unless expired (wall or monotonic)
                            if Date().timeIntervalSince1970 >= payload.expires_at || (expiresAtUptime > 0 && doneUptime >= expiresAtUptime) {
                                revokeAndPrompt(serverURL: serverURL, pubKey: pubKey, getKeyRaw: getKeyRaw)
                            }
                        case .rateLimited:
                            // Treat HTTP 429 transiently with backoff instead of immediate revocation
                            consecutiveRateLimitCount += 1
                            nextReverifyUptime = doneUptime + min(180.0, 45.0 + Double(consecutiveRateLimitCount) * 30.0)
                            if Date().timeIntervalSince1970 >= payload.expires_at || (expiresAtUptime > 0 && doneUptime >= expiresAtUptime) || consecutiveRateLimitCount >= 5 {
                                revokeAndPrompt(serverURL: serverURL, pubKey: pubKey, getKeyRaw: getKeyRaw)
                            }
                        default:
                            revokeAndPrompt(serverURL: serverURL, pubKey: pubKey, getKeyRaw: getKeyRaw)
                        }
                    }
                }
            }
        }

        guard let activeWindow = findKeyWindow(),
              let activeRoot = activeWindow.rootViewController else {
            return
        }

        if let menuLoadObj = authorizedMenuLoad {
            if let tdClass: AnyClass = objc_getClass("TDMenuController") as? AnyClass {
                let sharedSel = NSSelectorFromString("shared")
                if let sharedObj = (tdClass as AnyObject).perform(sharedSel)?.takeUnretainedValue(),
                   let menuVC = sharedObj as? UIViewController {
                    let loadedView = menuVC.viewIfLoaded
                    let currentWin = loadedView?.window
                    let detached = (loadedView == nil || loadedView?.superview == nil || currentWin == nil || currentWin?.isHidden == true)
                    let wrongParent = (menuVC.parent !== activeRoot)
                    let wrongWindow = (currentWin !== activeWindow)
                    if activeRoot.presentedViewController == nil,
                       (detached || wrongParent || wrongWindow),
                       (uptime - lastAttachAttemptUptime) >= 3.0 {
                        if detached {
                            attachMenu(menuLoadObj: menuLoadObj)
                            // Re-target activeWindow directly in case MenuLoad picked a stale scene window.
                            if menuVC.viewIfLoaded?.window !== activeWindow || menuVC.parent !== activeRoot {
                                attachMenu(menuLoadObj: menuLoadObj, preferredWindow: activeWindow)
                            }
                        } else {
                            attachMenu(menuLoadObj: menuLoadObj, preferredWindow: activeWindow)
                        }
                        TDMenuThemeStyler.applyToSharedTDMenu()
                    }
                    bringMenuToFrontIfNeeded(menuVC: menuVC, in: activeRoot)
                } else if activeRoot.presentedViewController == nil, (uptime - lastAttachAttemptUptime) >= 3.0 {
                    attachMenu(menuLoadObj: menuLoadObj)
                }
            } else if activeRoot.presentedViewController == nil, (uptime - lastAttachAttemptUptime) >= 3.0 {
                attachMenu(menuLoadObj: menuLoadObj)
            }
            return
        }

        // Standalone mode only (no KTAOV MenuLoad present)
        guard isStandaloneOverlayEnabled() else {
            return
        }
        if let overlayCls: AnyClass = NSClassFromString("KTImGuiOverlay") {
            let visSel = NSSelectorFromString("isVisible")
            var visible = false
            if (overlayCls as AnyObject).responds(to: visSel),
               let imp = class_getMethodImplementation(object_getClass(overlayCls), visSel) {
                typealias BoolFn = @convention(c) (AnyObject, Selector) -> Bool
                let fn = unsafeBitCast(imp, to: BoolFn.self)
                visible = fn(overlayCls as AnyObject, visSel)
            }
            if !visible {
                presentStandaloneOverlay(in: activeWindow, payload: payload, serverURL: serverURL, pubKey: pubKey, getKeyRaw: getKeyRaw)
            }
        }
    }

    @MainActor
    private static func revokeAndPrompt(serverURL: URL, pubKey: String, getKeyRaw: String?) {
        isAuthorized = false
        authStarted = false
        isReverifying = false
        consecutiveRateLimitCount = 0
        nextReverifyUptime = 0
        expiresAtUptime = 0
        lastServerIssuedAt = 0
        lastClockRollbackHandled = false
        lastAttachAttemptUptime = 0
        pendingMenuLoad = nil
        activePayload = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        hideStandaloneOverlay()
        presentAuthAndUnlock(menuLoadInstance: authorizedMenuLoad)
    }

    @MainActor
    private static func pickNormalWindow(from windows: [UIWindow]) -> UIWindow? {
        let candidates = windows.filter { !$0.isHidden && $0.rootViewController != nil && $0.windowLevel == .normal }
        return candidates.first(where: { $0.isKeyWindow }) ?? candidates.first
    }

    @MainActor
    private static func findKeyWindow() -> UIWindow? {
        if #available(iOS 15.0, *) {
            for scene in UIApplication.shared.connectedScenes {
                if let winScene = scene as? UIWindowScene,
                   let match = pickNormalWindow(from: winScene.windows) {
                    return match
                }
            }
        }
        return pickNormalWindow(from: UIApplication.shared.windows)
    }
    #endif
}
