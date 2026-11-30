// ios-sdk/Sources/KeyAuthSDK/TDMenuThemeStyler.swift
#if canImport(UIKit)
import ObjectiveC
import UIKit

/// Applies Midnight Indigo + Cyan Dark Glass styling to KTAOV.framework's TDMenuController at runtime.
@MainActor
enum TDMenuThemeStyler {
    private static var swizzled = false
    private static var isApplying = false

    private static let panelBg = UIColor(red: 0.055, green: 0.075, blue: 0.145, alpha: 0.96)
    private static let sidebarBg = UIColor(red: 0.043, green: 0.063, blue: 0.125, alpha: 0.98)
    private static let cardBg = UIColor(red: 0.086, green: 0.118, blue: 0.220, alpha: 0.96)
    private static let cyanAccent = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0)
    private static let indigoAccent = UIColor(red: 0.388, green: 0.400, blue: 0.945, alpha: 1.0)
    private static let borderStroke = UIColor(red: 0.165, green: 0.216, blue: 0.369, alpha: 1.0)
    private static let ruleStroke = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 0.24)

    static func installIfNeeded() {
        guard !swizzled else { return }
        swizzled = true

        if let tdMenuClass: AnyClass = objc_getClass("TDMenuController") as? AnyClass {
            for selName in ["loadView", "buildPage", "layoutMenu", "refreshState"] {
                swizzleVoidNoArg(cls: tdMenuClass, selectorName: selName)
            }
            swizzleSetMenuVisible(cls: tdMenuClass)
        }

        if let navBtnClass: AnyClass = objc_getClass("TDNavButton") as? AnyClass {
            swizzleNavSetAccent(cls: navBtnClass)
            swizzleNavLayoutSubviews(cls: navBtnClass)
        }
    }

    static func applyToSharedTDMenu() {
        guard let tdClass: AnyClass = objc_getClass("TDMenuController") as? AnyClass else { return }
        let sharedSel = NSSelectorFromString("shared")
        guard (tdClass as AnyObject).responds(to: sharedSel),
              let sharedObj = (tdClass as AnyObject).perform(sharedSel)?.takeUnretainedValue() as? UIViewController else {
            return
        }
        applyTheme(to: sharedObj)
    }

    private static func swizzleVoidNoArg(cls: AnyClass, selectorName: String) {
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
                        applyTheme(to: vc)
                    }
                } else {
                    DispatchQueue.main.async {
                        applyTheme(to: vc)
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
            if let vc = instance as? UIViewController {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        applyTheme(to: vc)
                    }
                } else {
                    DispatchQueue.main.async {
                        applyTheme(to: vc)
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
            if let col = colorArg as? UIColor, isGreenish(col) || isDarkNeutral(col) != .none {
                themed = isGreenish(col) ? cyanAccent : indigoAccent
            } else if colorArg is UIColor {
                themed = cyanAccent
            } else {
                themed = colorArg
            }
            origFn(btn, sel, themed)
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
            if let btn = instance as? UIButton {
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        rethemeSingleView(btn, insidePanel: false)
                    }
                }
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    static func applyTheme(to menuVC: UIViewController) {
        guard !isApplying, menuVC.isViewLoaded else { return }
        isApplying = true
        defer { isApplying = false }

        let panel = optionalView(menuVC, key: "panel")
        if let panel {
            panel.backgroundColor = panelBg
            panel.layer.cornerRadius = max(panel.layer.cornerRadius, 16)
            panel.layer.borderWidth = 1.25
            panel.layer.borderColor = cyanAccent.withAlphaComponent(0.55).cgColor
            rethemeSubtree(panel, insidePanel: true)
        }

        if let headerRule = optionalView(menuVC, key: "headerRule") {
            headerRule.backgroundColor = ruleStroke
        }
        if let sidebarRule = optionalView(menuVC, key: "sidebarRule") {
            sidebarRule.backgroundColor = ruleStroke
        }
        if let heading = optionalView(menuVC, key: "heading") as? UILabel {
            heading.textColor = UIColor(red: 0.92, green: 0.97, blue: 1.0, alpha: 1.0)
        }
        if let bubble = optionalView(menuVC, key: "bubble") {
            styleBubble(bubble, accent: cyanAccent)
        }
        if let aimBubble = optionalView(menuVC, key: "aimBubble") {
            styleBubble(aimBubble, accent: indigoAccent)
        }
        if let tabs = optionalArray(menuVC, key: "tabs") {
            for item in tabs {
                if let btn = item as? UIView {
                    rethemeSubtree(btn, insidePanel: false)
                }
            }
        }
    }

    private static func styleBubble(_ view: UIView, accent: UIColor) {
        view.layer.borderWidth = 1.5
        view.layer.borderColor = accent.withAlphaComponent(0.85).cgColor
        view.layer.shadowColor = accent.cgColor
        view.layer.shadowRadius = 7.0
        view.layer.shadowOpacity = 0.45
        view.layer.shadowOffset = .zero
        rethemeSubtree(view, insidePanel: false)
    }

    private static func rethemeSubtree(_ view: UIView, insidePanel: Bool) {
        rethemeSingleView(view, insidePanel: insidePanel)
        for sub in view.subviews {
            rethemeSubtree(sub, insidePanel: insidePanel)
        }
    }

    private static func rethemeSingleView(_ view: UIView, insidePanel: Bool) {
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
        } else if let img = view as? UIImageView {
            if let tc = img.tintColor, isGreenish(tc) {
                img.tintColor = cyanAccent
            }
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
                    if view.layer.cornerRadius >= 6 && view.layer.borderWidth < 0.5 {
                        view.layer.borderWidth = 0.8
                        view.layer.borderColor = borderStroke.cgColor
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
        if let cgBg = layer.backgroundColor {
            let col = UIColor(cgColor: cgBg)
            if isGreenish(col) {
                layer.backgroundColor = cyanAccent.cgColor
            }
        }
        if let cgBorder = layer.borderColor {
            let col = UIColor(cgColor: cgBorder)
            if isGreenish(col) {
                layer.borderColor = cyanAccent.withAlphaComponent(0.75).cgColor
            }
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

    private static func isDarkNeutral(_ color: UIColor) -> NeutralTone {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a), a > 0.35 else {
            return .none
        }
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        guard maxC < 0.28, (maxC - minC) < 0.06 else {
            return .none
        }
        return maxC < 0.12 ? .deep : .card
    }

    private static func isGreenish(_ color: UIColor) -> Bool {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a), a > 0.15 else {
            return false
        }
        return g > 0.35 && (g - r) > 0.12 && (g - b) > 0.10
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
#endif
