// ios-sdk/Sources/KeyAuthSDK/KTDashboardView.swift
#if canImport(UIKit)
import ObjectiveC
import UIKit

/// Visual design tokens for the modern Pro Glass dashboard.
@MainActor
enum KTDashTheme {
    static let shellBg = UIColor(red: 0.035, green: 0.051, blue: 0.102, alpha: 0.97)
    static let railBg = UIColor(red: 0.024, green: 0.035, blue: 0.075, alpha: 0.98)
    static let headerBg = UIColor(red: 0.043, green: 0.067, blue: 0.133, alpha: 0.96)
    static let cardBg = UIColor(red: 0.067, green: 0.098, blue: 0.184, alpha: 0.96)
    static let cardElevated = UIColor(red: 0.094, green: 0.141, blue: 0.263, alpha: 0.98)
    static let border = UIColor(red: 0.165, green: 0.235, blue: 0.420, alpha: 0.90)
    static let cyan = UIColor(red: 0.220, green: 0.741, blue: 0.973, alpha: 1.0)
    static let indigo = UIColor(red: 0.388, green: 0.400, blue: 0.945, alpha: 1.0)
    static let emerald = UIColor(red: 0.165, green: 0.855, blue: 0.620, alpha: 1.0)
    static let amber = UIColor(red: 0.961, green: 0.659, blue: 0.145, alpha: 1.0)
    static let rose = UIColor(red: 0.973, green: 0.353, blue: 0.478, alpha: 1.0)
    static let textPrimary = UIColor(red: 0.945, green: 0.973, blue: 1.000, alpha: 1.0)
    static let textSecondary = UIColor(red: 0.604, green: 0.686, blue: 0.824, alpha: 1.0)
}

@MainActor
private protocol KTDashSyncable: AnyObject {
    func syncFromNative()
}

/// Complete custom UI/UX dashboard hosted over TDMenuController.panel while driving all native KTAOV hooks.
@MainActor
final class KTDashboardView: UIView, UIGestureRecognizerDelegate {
    static let viewTag = 0x4B54_4442

    private struct TabSpec {
        let index: Int
        let title: String
        let subtitle: String
        let symbol: String
    }

    private let tabSpecs: [TabSpec] = [
        TabSpec(index: 0, title: "MAIN", subtitle: "Tổng quan & Key", symbol: "shield.lefthalf.filled"),
        TabSpec(index: 1, title: "AIMBOT", subtitle: "Hỗ trợ ngắm", symbol: "scope"),
        TabSpec(index: 2, title: "MODSKIN", subtitle: "Trang phục & Sảnh", symbol: "sparkles"),
        TabSpec(index: 3, title: "AUTO", subtitle: "Đổi đồ & Phép", symbol: "bolt.fill"),
        TabSpec(index: 4, title: "MACRO", subtitle: "Combo & Phím", symbol: "slider.horizontal.3"),
    ]

    weak var menuVC: UIViewController?

    private let topGlowView = UIView()
    private let topGlowGrad = CAGradientLayer()
    private let headerView = UIView()
    private let logoBadge = UIView()
    private let logoIcon = UIImageView()
    private let brandLabel = UILabel()
    private let proPill = UILabel()
    private let statusChip = UIButton(type: .system)
    private let captureBtn = UIButton(type: .system)
    private let fpsSeg = UISegmentedControl(items: ["60 FPS", "120 FPS"])
    private let closeBtn = UIButton(type: .system)
    private let headerDivider = UIView()

    private let railScroll = UIScrollView()
    private let railDivider = UIView()
    private var navButtons: [KTDashRailButton] = []

    private let contentScroll = UIScrollView()
    private let contentStack = UIView()

    private var syncables: [KTDashSyncable] = []
    private var licenseCard: KTLicenseHeroCard?
    private var macroHostContainer: UIView?
    private weak var embeddedMerPage: UIView?
    private weak var originalMerSuperview: UIView?

    private var tabOffsets: [Int: CGPoint] = [:]
    private var lastBuiltTabIndex: Int = -1
    private var lastFingerprint: String = ""
    private var dragStartCenter: CGPoint = .zero
    private var liveTimer: Timer?
    private var isDraggingEquip = false

    private static let tdRowClass: AnyClass? = objc_getClass("TDRow") as? AnyClass
    private static let tdSliderClass: AnyClass? = objc_getClass("TDSlider") as? AnyClass

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupChrome()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        liveTimer?.invalidate()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            startLiveTimer()
        } else {
            liveTimer?.invalidate()
            liveTimer = nil
        }
    }

    private func startLiveTimer() {
        liveTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickLiveUpdates()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        liveTimer = timer
    }

    private func tickLiveUpdates() {
        guard !isHidden, alpha > 0.05, window != nil else { return }
        updateLicenseHeaderChip()
        licenseCard?.refreshCountdown()
        if !isDraggingEquip {
            syncLiveState()
        }
    }

    // MARK: - Chrome Setup

    private func setupChrome() {
        tag = Self.viewTag
        backgroundColor = KTDashTheme.shellBg
        layer.cornerRadius = 20
        layer.masksToBounds = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]

        // Top ambient gradient line
        topGlowView.isUserInteractionEnabled = false
        topGlowGrad.startPoint = CGPoint(x: 0, y: 0.5)
        topGlowGrad.endPoint = CGPoint(x: 1, y: 0.5)
        topGlowGrad.colors = [
            KTDashTheme.cyan.withAlphaComponent(0.0).cgColor,
            KTDashTheme.cyan.withAlphaComponent(0.95).cgColor,
            KTDashTheme.indigo.withAlphaComponent(0.95).cgColor,
            KTDashTheme.emerald.withAlphaComponent(0.0).cgColor,
        ]
        topGlowView.layer.addSublayer(topGlowGrad)

        // Header bar (draggable)
        headerView.backgroundColor = KTDashTheme.headerBg
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleHeaderPan(_:)))
        pan.delegate = self
        headerView.addGestureRecognizer(pan)
        addSubview(headerView)

        logoBadge.layer.cornerRadius = 9
        logoBadge.layer.borderWidth = 1.0
        logoBadge.layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.60).cgColor
        logoBadge.backgroundColor = UIColor(red: 0.067, green: 0.165, blue: 0.314, alpha: 1.0)
        headerView.addSubview(logoBadge)

        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)
            logoIcon.image = UIImage(systemName: "bolt.shield.fill", withConfiguration: cfg)
                ?? UIImage(systemName: "shield.fill", withConfiguration: cfg)
        }
        logoIcon.contentMode = .scaleAspectFit
        logoIcon.tintColor = KTDashTheme.cyan
        logoBadge.addSubview(logoIcon)

        brandLabel.text = "KT AOV"
        brandLabel.font = .systemFont(ofSize: 14.5, weight: .heavy)
        brandLabel.textColor = KTDashTheme.textPrimary
        headerView.addSubview(brandLabel)

        proPill.text = "PRO"
        proPill.font = .systemFont(ofSize: 9.5, weight: .black)
        proPill.textColor = UIColor(red: 0.035, green: 0.055, blue: 0.118, alpha: 1.0)
        proPill.backgroundColor = KTDashTheme.cyan
        proPill.textAlignment = .center
        proPill.layer.cornerRadius = 5
        proPill.layer.masksToBounds = true
        headerView.addSubview(proPill)

        statusChip.titleLabel?.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        statusChip.layer.cornerRadius = 8
        statusChip.layer.borderWidth = 0.9
        statusChip.contentEdgeInsets = UIEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        statusChip.addTarget(self, action: #selector(statusChipTapped), for: .touchUpInside)
        headerView.addSubview(statusChip)

        captureBtn.titleLabel?.font = .systemFont(ofSize: 11, weight: .semibold)
        captureBtn.layer.cornerRadius = 9
        captureBtn.layer.borderWidth = 1.0
        captureBtn.contentEdgeInsets = UIEdgeInsets(top: 4, left: 9, bottom: 4, right: 9)
        captureBtn.addTarget(self, action: #selector(captureTapped), for: .touchUpInside)
        headerView.addSubview(captureBtn)

        fpsSeg.selectedSegmentIndex = 0
        fpsSeg.backgroundColor = KTDashTheme.railBg
        if #available(iOS 13.0, *) {
            fpsSeg.selectedSegmentTintColor = KTDashTheme.indigo
        }
        fpsSeg.layer.cornerRadius = 9
        fpsSeg.layer.borderWidth = 1.0
        fpsSeg.layer.borderColor = KTDashTheme.border.cgColor
        fpsSeg.setTitleTextAttributes([.foregroundColor: UIColor.white, .font: UIFont.systemFont(ofSize: 10.5, weight: .bold)], for: .selected)
        fpsSeg.setTitleTextAttributes([.foregroundColor: KTDashTheme.textSecondary, .font: UIFont.systemFont(ofSize: 10.5, weight: .semibold)], for: .normal)
        fpsSeg.addTarget(self, action: #selector(fpsSegChanged), for: .valueChanged)
        headerView.addSubview(fpsSeg)

        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
            closeBtn.setImage(UIImage(systemName: "xmark", withConfiguration: cfg), for: .normal)
        } else {
            closeBtn.setTitle("✕", for: .normal)
        }
        closeBtn.tintColor = UIColor(red: 1.0, green: 0.62, blue: 0.70, alpha: 1.0)
        closeBtn.backgroundColor = UIColor(red: 0.22, green: 0.08, blue: 0.14, alpha: 0.96)
        closeBtn.layer.cornerRadius = 15
        closeBtn.layer.borderWidth = 1.0
        closeBtn.layer.borderColor = KTDashTheme.rose.withAlphaComponent(0.60).cgColor
        closeBtn.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        headerView.addSubview(closeBtn)

        headerDivider.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.22)
        addSubview(headerDivider)
        addSubview(topGlowView)

        // Left navigation rail
        railScroll.backgroundColor = KTDashTheme.railBg
        railScroll.showsVerticalScrollIndicator = false
        railScroll.alwaysBounceVertical = false
        addSubview(railScroll)

        for spec in tabSpecs {
            let btn = KTDashRailButton(title: spec.title, subtitle: spec.subtitle, symbol: spec.symbol)
            btn.tag = spec.index
            btn.addTarget(self, action: #selector(tabButtonTapped(_:)), for: .touchUpInside)
            railScroll.addSubview(btn)
            navButtons.append(btn)
        }

        railDivider.backgroundColor = KTDashTheme.border.withAlphaComponent(0.60)
        addSubview(railDivider)

        // Main content scroll
        contentScroll.backgroundColor = .clear
        contentScroll.showsVerticalScrollIndicator = true
        contentScroll.alwaysBounceVertical = true
        contentScroll.keyboardDismissMode = .onDrag
        addSubview(contentScroll)

        contentScroll.addSubview(contentStack)

        updateLicenseHeaderChip()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        guard w > 40, h > 40 else { return }

        let headerH: CGFloat = 50
        topGlowView.frame = CGRect(x: 20, y: 0, width: max(60, w - 40), height: 2.5)
        topGlowGrad.frame = topGlowView.bounds

        headerView.frame = CGRect(x: 0, y: 0, width: w, height: headerH)
        headerDivider.frame = CGRect(x: 0, y: headerH, width: w, height: 1)

        // Header layout
        logoBadge.frame = CGRect(x: 12, y: (headerH - 30) * 0.5, width: 30, height: 30)
        logoIcon.frame = logoBadge.bounds.insetBy(dx: 6, dy: 6)

        brandLabel.sizeToFit()
        brandLabel.frame = CGRect(x: logoBadge.frame.maxX + 8, y: (headerH - 20) * 0.5, width: brandLabel.bounds.width, height: 20)
        proPill.frame = CGRect(x: brandLabel.frame.maxX + 6, y: (headerH - 16) * 0.5, width: 30, height: 16)

        let closeSize: CGFloat = 30
        closeBtn.frame = CGRect(x: w - closeSize - 10, y: (headerH - closeSize) * 0.5, width: closeSize, height: closeSize)

        let fpsW: CGFloat = (w >= 560) ? 108 : 88
        fpsSeg.frame = CGRect(x: closeBtn.frame.minX - fpsW - 8, y: (headerH - 28) * 0.5, width: fpsW, height: 28)

        let capW: CGFloat = (w >= 560) ? 94 : 78
        captureBtn.frame = CGRect(x: fpsSeg.frame.minX - capW - 7, y: (headerH - 28) * 0.5, width: capW, height: 28)

        let chipX = proPill.frame.maxX + 8
        let chipMaxW = max(0, captureBtn.frame.minX - chipX - 8)
        if chipMaxW >= 74 {
            statusChip.isHidden = false
            let desiredW = min(chipMaxW, 138)
            statusChip.frame = CGRect(x: chipX, y: (headerH - 24) * 0.5, width: desiredW, height: 24)
        } else {
            statusChip.isHidden = true
        }

        // Rail + Content regions
        let bodyY = headerH + 1
        let bodyH = max(40, h - bodyY)
        let railW: CGFloat = (w >= 620) ? 144 : (w >= 500 ? 126 : 110)
        railScroll.frame = CGRect(x: 0, y: bodyY, width: railW, height: bodyH)
        railDivider.frame = CGRect(x: railW, y: bodyY, width: 1, height: bodyH)

        let railPad: CGFloat = 8
        let btnH: CGFloat = min(54, max(42, (bodyH - railPad * 2 - 4 * 7) / 5))
        var ry: CGFloat = railPad
        for btn in navButtons {
            btn.frame = CGRect(x: railPad, y: ry, width: railW - railPad * 2, height: btnH)
            ry += btnH + 7
        }
        railScroll.contentSize = CGSize(width: railW, height: max(bodyH, ry + railPad))

        let contentX = railW + 1
        let contentW = max(120, w - contentX)
        let oldContentW = contentScroll.bounds.width
        contentScroll.frame = CGRect(x: contentX, y: bodyY, width: contentW, height: bodyH)

        if abs(oldContentW - contentW) > 1.0, let menuVC {
            rebuildFromMenu(menuVC, force: true)
        }
    }

    // MARK: - Build & Sync From TDMenuController

    func rebuildFromMenu(_ menuVC: UIViewController, force: Bool = false) {
        self.menuVC = menuVC
        let tabIndex = currentTabIndex(of: menuVC)

        if lastBuiltTabIndex >= 0 && lastBuiltTabIndex != tabIndex {
            tabOffsets[lastBuiltTabIndex] = contentScroll.contentOffset
        }

        updateRailSelection(tabIndex: tabIndex)
        syncHeaderControls(from: menuVC)
        restoreMerPageIfNeeded(tabIndex: tabIndex, menuVC: menuVC)

        guard let pageContent = TDMenuThemeStyler.optionalView(menuVC, key: "pageContent") else { return }
        let fingerprint = computeFingerprint(tabIndex: tabIndex, pageContent: pageContent, width: contentScroll.bounds.width)
        if !force && fingerprint == lastFingerprint && !syncables.isEmpty {
            syncLiveState()
            return
        }
        lastFingerprint = fingerprint

        if lastBuiltTabIndex == tabIndex {
            tabOffsets[tabIndex] = contentScroll.contentOffset
        }
        lastBuiltTabIndex = tabIndex

        // Clear existing dashboard cards
        for sub in contentStack.subviews {
            sub.removeFromSuperview()
        }
        syncables.removeAll()
        licenseCard = nil
        macroHostContainer = nil

        let availW = max(200, contentScroll.bounds.width)
        let padX: CGFloat = availW >= 420 ? 14 : 10
        let innerW = max(160, availW - padX * 2)
        var cursorY: CGFloat = 12

        // 1) MAIN tab injects the License & Device Hero Card right at top
        if tabIndex == 0 {
            let hero = KTLicenseHeroCard(width: innerW)
            hero.frame.origin = CGPoint(x: padX, y: cursorY)
            contentStack.addSubview(hero)
            licenseCard = hero
            cursorY = hero.frame.maxY + 14
        }

        // 2) Sort backing views in visual layout order (y bucket, then x)
        let sortedNative = pageContent.subviews.sorted { a, b in
            let ya = Int((a.frame.minY / 8.0).rounded())
            let yb = Int((b.frame.minY / 8.0).rounded())
            if ya != yb { return ya < yb }
            return a.frame.minX < b.frame.minX
        }

        // Skip native bottom equipment note + paired icon/hairline
        var skippedViews = Set<ObjectIdentifier>()
        for v in sortedNative {
            if let lbl = v as? UILabel, let txt = lbl.text,
               (txt.contains("đổi thứ tự") || txt.contains("Giữ để") || txt.contains("Một nút kích hoạt") || txt.contains("Chạm logo để mở/đóng")) {
                skippedViews.insert(ObjectIdentifier(lbl))
                let refY = lbl.frame.minY
                for near in sortedNative where near !== lbl {
                    let dy = near.frame.minY - refY
                    if dy >= -14 && dy <= 10 && (near.frame.height <= 2 || (near is UIImageView && near.frame.width <= 24)) {
                        skippedViews.insert(ObjectIdentifier(near))
                    }
                }
            }
        }

        var equipTiles: [UIView] = []
        var consumedModSkinSafety = false
        var i = 0
        while i < sortedNative.count {
            let v = sortedNative[i]
            let oid = ObjectIdentifier(v)
            if skippedViews.contains(oid) {
                i += 1
                continue
            }

            let aid = v.accessibilityIdentifier ?? ""
            if aid == TDMenuThemeStyler.fullSlotTileID ||
                aid == TDMenuThemeStyler.equipHintBannerID ||
                aid == TDMenuThemeStyler.antiHistoryTileID {
                i += 1
                continue
            }

            if aid == TDMenuThemeStyler.equipTileID {
                equipTiles.append(v)
                i += 1
                continue
            }

            // Flush collected equipment tiles if something follows them
            if !equipTiles.isEmpty {
                cursorY = appendEquipmentSection(tiles: equipTiles, at: cursorY, padX: padX, width: innerW, menuVC: menuVC)
                equipTiles.removeAll()
            }

            // Thin divider lines (handled cleanly by card spacing)
            if !(v is UILabel) && !(v is UIControl) && !(v is UIImageView) && v.frame.height <= 2.5 && v.subviews.isEmpty {
                i += 1
                continue
            }
            if v is UIImageView && v.frame.width <= 22 && v.frame.height <= 22 {
                i += 1
                continue
            }

            // Native TDRow
            if let tdRowClass = Self.tdRowClass, v.isKind(of: tdRowClass) {
                let rowCard = makeCardForNativeRow(v, width: innerW, menuVC: menuVC)
                rowCard.frame.origin = CGPoint(x: padX, y: cursorY)
                contentStack.addSubview(rowCard)
                if let sync = rowCard as? KTDashSyncable { syncables.append(sync) }
                cursorY = rowCard.frame.maxY + 8
                i += 1
                continue
            }

            // Native TDSlider
            if let tdSliderClass = Self.tdSliderClass, v.isKind(of: tdSliderClass) {
                let sliderCard = KTDashSliderCard(nativeSliderView: v, width: innerW)
                sliderCard.frame.origin = CGPoint(x: padX, y: cursorY)
                contentStack.addSubview(sliderCard)
                syncables.append(sliderCard)
                cursorY = sliderCard.frame.maxY + 8
                i += 1
                continue
            }

            // Native UISegmentedControl
            if let seg = v as? UISegmentedControl {
                let segCard = KTDashSegmentedCard(nativeSeg: seg, width: innerW)
                segCard.frame.origin = CGPoint(x: padX, y: cursorY)
                contentStack.addSubview(segCard)
                syncables.append(segCard)
                cursorY = segCard.frame.maxY + 8
                i += 1
                continue
            }

            // Native UITextField
            if let tf = v as? UITextField {
                let tfCard = KTDashTextFieldCard(nativeField: tf, width: innerW)
                tfCard.frame.origin = CGPoint(x: padX, y: cursorY)
                contentStack.addSubview(tfCard)
                syncables.append(tfCard)
                cursorY = tfCard.frame.maxY + 8
                i += 1
                continue
            }

            // Standalone UIButton (e.g., Star rating edit button in ModSkin)
            if let btn = v as? UIButton {
                let btnCard = KTDashButtonCard(nativeButton: btn, width: innerW)
                btnCard.frame.origin = CGPoint(x: padX, y: cursorY)
                contentStack.addSubview(btnCard)
                syncables.append(btnCard)
                cursorY = btnCard.frame.maxY + 8
                i += 1
                continue
            }

            // Native UILabel (Section header or Note)
            if let lbl = v as? UILabel, let text = lbl.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                let isWarning = text.uppercased().contains("LƯU Ý") || text.contains("nguy hiểm") || text.contains("ban 3 năm")
                let isSection = !isWarning && lbl.font.pointSize <= 11.2 && text.count <= 44 && !text.contains("•") && text == text.uppercased()

                if isSection {
                    if cursorY > 20 { cursorY += 4 }
                    let sec = KTDashSectionHeader(title: text, width: innerW)
                    sec.frame.origin = CGPoint(x: padX, y: cursorY)
                    contentStack.addSubview(sec)
                    cursorY = sec.frame.maxY + 6

                    if tabIndex == 2 && !consumedModSkinSafety && text.contains("AN TOÀN") {
                        consumedModSkinSafety = true
                        cursorY = appendModSkinFix3yCard(at: cursorY, padX: padX, width: innerW)
                    }
                } else {
                    let note = KTDashNoteCard(text: text, isWarning: isWarning, width: innerW)
                    note.frame.origin = CGPoint(x: padX, y: cursorY)
                    contentStack.addSubview(note)
                    cursorY = note.frame.maxY + 10
                }
                i += 1
                continue
            }

            i += 1
        }

        if !equipTiles.isEmpty {
            cursorY = appendEquipmentSection(tiles: equipTiles, at: cursorY, padX: padX, width: innerW, menuVC: menuVC)
        }

        if tabIndex == 2 && !consumedModSkinSafety {
            let sec = KTDashSectionHeader(title: "CHẾ ĐỘ AN TOÀN • SKIN", width: innerW)
            sec.frame.origin = CGPoint(x: padX, y: cursorY)
            contentStack.addSubview(sec)
            cursorY = sec.frame.maxY + 6
            cursorY = appendModSkinFix3yCard(at: cursorY, padX: padX, width: innerW)
        }

        // Embed MerHUD merPage inside MACRO tab if present and non-empty
        if tabIndex == 4, let merPage = TDMenuThemeStyler.optionalView(menuVC, key: "merPage"), !merPage.subviews.isEmpty {
            cursorY += 4
            let sec = KTDashSectionHeader(title: "BẢNG MACRO NÂNG CAO", width: innerW)
            sec.frame.origin = CGPoint(x: padX, y: cursorY)
            contentStack.addSubview(sec)
            cursorY = sec.frame.maxY + 6

            let merH = max(140, merPage.bounds.height > 20 ? merPage.bounds.height : 200)
            let host = UIView(frame: CGRect(x: padX, y: cursorY, width: innerW, height: merH))
            host.backgroundColor = KTDashTheme.cardBg
            host.layer.cornerRadius = 14
            host.layer.borderWidth = 1.0
            host.layer.borderColor = KTDashTheme.border.cgColor
            host.layer.masksToBounds = true
            contentStack.addSubview(host)
            macroHostContainer = host

            if originalMerSuperview == nil {
                originalMerSuperview = merPage.superview
            }
            embeddedMerPage = merPage
            merPage.isHidden = false
            merPage.isUserInteractionEnabled = true
            merPage.frame = host.bounds
            host.addSubview(merPage)
            cursorY = host.frame.maxY + 12
        }

        let totalH = max(contentScroll.bounds.height, cursorY + 14)
        contentStack.frame = CGRect(x: 0, y: 0, width: availW, height: totalH)
        contentScroll.contentSize = CGSize(width: availW, height: totalH)

        let savedOffset = tabOffsets[tabIndex] ?? .zero
        let maxOffY = max(0, totalH - contentScroll.bounds.height)
        contentScroll.contentOffset = CGPoint(x: 0, y: min(savedOffset.y, maxOffY))

        updateLicenseHeaderChip()
    }

    private func restoreMerPageIfNeeded(tabIndex: Int, menuVC: UIViewController) {
        guard tabIndex != 4,
              let merPage = embeddedMerPage,
              merPage.superview === macroHostContainer else { return }
        if let restoreParent = originalMerSuperview ?? TDMenuThemeStyler.optionalView(menuVC, key: "scroll") {
            merPage.isHidden = true
            restoreParent.addSubview(merPage)
        }
        embeddedMerPage = nil
    }

    private func appendModSkinFix3yCard(at y: CGFloat, padX: CGFloat, width: CGFloat) -> CGFloat {
        let card = KTDashCustomToggleCard(
            title: "Ẩn Skin Mod LSĐ (Fix3Y)",
            subtitle: "Chống lộ skin mod lịch sử đấu & văng sảnh",
            symbol: "eye.slash.fill",
            accent: KTDashTheme.emerald,
            width: width,
            getter: { TDMenuThemeStyler.isFix3yEnabled() },
            setter: { TDMenuThemeStyler.setFix3yEnabled($0) }
        )
        card.frame.origin = CGPoint(x: padX, y: y)
        contentStack.addSubview(card)
        syncables.append(card)
        return card.frame.maxY + 8
    }

    private func appendEquipmentSection(
        tiles: [UIView],
        at startY: CGFloat,
        padX: CGFloat,
        width: CGFloat,
        menuVC: UIViewController
    ) -> CGFloat {
        var y = startY
        let sec = KTDashSectionHeader(title: "ƯU TIÊN ĐỔI TRANG BỊ", width: width)
        sec.frame.origin = CGPoint(x: padX, y: y)
        contentStack.addSubview(sec)
        y = sec.frame.maxY + 6

        // Instruction banner cleanly ABOVE the equipment controls & grid
        let hint = KTDashNoteCard(
            text: "Chạm vào ô để chọn/bỏ đồ • Kéo icon ≡ hoặc giữ 0.25s để kéo thả đổi thứ tự ưu tiên",
            isWarning: false,
            width: width
        )
        hint.frame.origin = CGPoint(x: padX, y: y)
        contentStack.addSubview(hint)
        y = hint.frame.maxY + 8

        let fullSlotCard = KTDashCustomToggleCard(
            title: "Chỉ đổi khi full đồ",
            subtitle: "Đủ 6 ô mới bắt đầu bán & đổi trang bị",
            symbol: "square.grid.3x2.fill",
            accent: KTDashTheme.cyan,
            width: width,
            getter: { TDMenuThemeStyler.isFullSlotEnabled() },
            setter: { TDMenuThemeStyler.setFullSlotEnabled($0) }
        )
        fullSlotCard.frame.origin = CGPoint(x: padX, y: y)
        contentStack.addSubview(fullSlotCard)
        syncables.append(fullSlotCard)
        y = fullSlotCard.frame.maxY + 10

        let grid = KTDashEquipmentGridView(
            nativeTiles: tiles.sorted { $0.tag < $1.tag },
            menuVC: menuVC,
            width: width,
            dragStateChanged: { [weak self] dragging in
                self?.isDraggingEquip = dragging
                self?.contentScroll.isScrollEnabled = !dragging
            }
        )
        grid.frame.origin = CGPoint(x: padX, y: y)
        contentStack.addSubview(grid)
        syncables.append(grid)
        return grid.frame.maxY + 12
    }

    private func makeCardForNativeRow(_ row: UIView, width: CGFloat, menuVC: UIViewController) -> UIView {
        let titleLbl = TDMenuThemeStyler.optionalView(row, key: "title") as? UILabel
        let detailLbl = TDMenuThemeStyler.optionalView(row, key: "detail") as? UILabel
        let badgeLbl = TDMenuThemeStyler.optionalView(row, key: "badge") as? UILabel
        let badgeUpper = (badgeLbl?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()

        if badgeUpper == "BẬT" || badgeUpper == "ON" || badgeUpper == "TẮT" || badgeUpper == "OFF" {
            return KTDashToggleCard(nativeRow: row, width: width)
        }
        return KTDashActionCard(nativeRow: row, menuVC: menuVC, width: width, fallbackTitle: titleLbl?.text ?? "", fallbackDetail: detailLbl?.text ?? "")
    }

    func syncLiveState() {
        if let menuVC {
            syncHeaderControls(from: menuVC)
        }
        for item in syncables {
            item.syncFromNative()
        }
    }

    private func syncHeaderControls(from menuVC: UIViewController) {
        let isHiddenCap = UserDefaults.standard.bool(forKey: "HideHacker")
        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 10.5, weight: .bold)
            let sym = isHiddenCap ? "eye.slash.fill" : "eye.fill"
            captureBtn.setImage(UIImage(systemName: sym, withConfiguration: cfg), for: .normal)
        }
        captureBtn.setTitle(isHiddenCap ? " Đã ẩn" : " Ẩn quay", for: .normal)
        if isHiddenCap {
            captureBtn.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.18)
            captureBtn.layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.80).cgColor
            captureBtn.tintColor = KTDashTheme.cyan
            captureBtn.setTitleColor(KTDashTheme.textPrimary, for: .normal)
        } else {
            captureBtn.backgroundColor = KTDashTheme.cardBg
            captureBtn.layer.borderColor = KTDashTheme.border.cgColor
            captureBtn.tintColor = KTDashTheme.textSecondary
            captureBtn.setTitleColor(KTDashTheme.textSecondary, for: .normal)
        }

        if let nativeFPS = TDMenuThemeStyler.optionalView(menuVC, key: "fpsControl") as? UISegmentedControl {
            if nativeFPS.selectedSegmentIndex >= 0 && nativeFPS.selectedSegmentIndex < fpsSeg.numberOfSegments {
                fpsSeg.selectedSegmentIndex = nativeFPS.selectedSegmentIndex
            }
        }
    }

    private func updateLicenseHeaderChip() {
        guard let snap = KeyAuthGate.currentLicenseSnapshot(), snap.expiresAt > 0 else {
            statusChip.setTitle("● Key Active", for: .normal)
            statusChip.setTitleColor(KTDashTheme.emerald, for: .normal)
            statusChip.backgroundColor = KTDashTheme.emerald.withAlphaComponent(0.14)
            statusChip.layer.borderColor = KTDashTheme.emerald.withAlphaComponent(0.45).cgColor
            return
        }
        let rem = max(0, snap.expiresAt - Date().timeIntervalSince1970)
        let text = Self.formatShortRemaining(rem)
        let isLow = rem < 3600
        let col = isLow ? KTDashTheme.amber : KTDashTheme.emerald
        statusChip.setTitle("● \(text)", for: .normal)
        statusChip.setTitleColor(col, for: .normal)
        statusChip.backgroundColor = col.withAlphaComponent(0.14)
        statusChip.layer.borderColor = col.withAlphaComponent(0.45).cgColor
    }

    fileprivate static func formatShortRemaining(_ seconds: TimeInterval) -> String {
        if seconds <= 0 { return "Hết hạn" }
        let total = Int(seconds)
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let mins = (total % 3600) / 60
        if days > 0 { return "\(days)n \(hours)g" }
        if hours > 0 { return "\(hours)g \(mins)p" }
        let secs = total % 60
        return "\(mins)p \(secs)s"
    }

    fileprivate static func formatFullRemaining(_ seconds: TimeInterval) -> String {
        if seconds <= 0 { return "Đã hết hạn" }
        let total = Int(seconds)
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let mins = (total % 3600) / 60
        let secs = total % 60
        if days > 0 {
            return "\(days) ngày \(hours) giờ \(mins) phút"
        }
        return String(format: "%02d giờ %02d phút %02d giây", hours, mins, secs)
    }

    private func updateRailSelection(tabIndex: Int) {
        for btn in navButtons {
            btn.setSelectedState(btn.tag == tabIndex)
        }
    }

    private func currentTabIndex(of menuVC: UIViewController) -> Int {
        let sel = NSSelectorFromString("tabIndex")
        guard menuVC.responds(to: sel),
              let n = menuVC.value(forKey: "tabIndex") as? NSNumber else {
            return 0
        }
        return n.intValue
    }

    private func computeFingerprint(tabIndex: Int, pageContent: UIView, width: CGFloat) -> String {
        var parts = ["t:\(tabIndex)", "w:\(Int(width.rounded()))", "c:\(pageContent.subviews.count)"]
        for v in pageContent.subviews {
            let ptr = Unmanaged.passUnretained(v).toOpaque()
            parts.append("\(ptr)")
        }
        return parts.joined(separator: "|")
    }

    // MARK: - Actions

    @objc private func tabButtonTapped(_ sender: UIControl) {
        let targetIndex = sender.tag
        updateRailSelection(tabIndex: targetIndex)
        guard let menuVC else { return }

        if let tabs = TDMenuThemeStyler.optionalArray(menuVC, key: "tabs"),
           targetIndex >= 0 && targetIndex < tabs.count,
           let nativeBtn = tabs[targetIndex] as? UIButton {
            let sel = NSSelectorFromString("selectTab:")
            if menuVC.responds(to: sel) {
                _ = menuVC.perform(sel, with: nativeBtn)
            } else {
                nativeBtn.sendActions(for: .touchUpInside)
            }
        }
        rebuildFromMenu(menuVC, force: true)
    }

    @objc private func statusChipTapped() {
        guard let mainBtn = navButtons.first else { return }
        tabButtonTapped(mainBtn)
    }

    @objc private func captureTapped() {
        guard let menuVC else { return }
        let sel = NSSelectorFromString("toggleCapture")
        if menuVC.responds(to: sel) {
            _ = menuVC.perform(sel)
        } else if let btn = TDMenuThemeStyler.optionalView(menuVC, key: "captureButton") as? UIButton {
            btn.sendActions(for: .touchUpInside)
        }
        syncHeaderControls(from: menuVC)
    }

    @objc private func fpsSegChanged() {
        guard let menuVC else { return }
        if let nativeFPS = TDMenuThemeStyler.optionalView(menuVC, key: "fpsControl") as? UISegmentedControl {
            nativeFPS.selectedSegmentIndex = fpsSeg.selectedSegmentIndex
            let sel = NSSelectorFromString("fpsChanged:")
            if menuVC.responds(to: sel) {
                _ = menuVC.perform(sel, with: nativeFPS)
            } else {
                nativeFPS.sendActions(for: .valueChanged)
            }
        }
    }

    @objc private func closeTapped() {
        guard let menuVC else { return }
        let sel = NSSelectorFromString("closeMenu")
        if menuVC.responds(to: sel) {
            _ = menuVC.perform(sel)
        } else if let btn = TDMenuThemeStyler.optionalView(menuVC, key: "closeButton") as? UIButton {
            btn.sendActions(for: .touchUpInside)
        }
    }

    // MARK: - Smooth Header Dragging

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var cursor: UIView? = touch.view
        while let v = cursor, v !== headerView {
            if v is UIControl { return false }
            cursor = v.superview
        }
        return true
    }

    @objc private func handleHeaderPan(_ gr: UIPanGestureRecognizer) {
        guard let panel = superview, let host = panel.superview else { return }
        switch gr.state {
        case .began:
            dragStartCenter = panel.center
        case .changed:
            let t = gr.translation(in: host)
            let insets = host.safeAreaInsets
            let halfW = panel.bounds.width * 0.5
            let halfH = panel.bounds.height * 0.5
            let minX = insets.left + 6 + halfW
            let maxX = max(minX, host.bounds.width - insets.right - 6 - halfW)
            let minY = insets.top + 6 + halfH
            let maxY = max(minY, host.bounds.height - insets.bottom - 6 - halfH)
            let nx = min(maxX, max(minX, dragStartCenter.x + t.x))
            let ny = min(maxY, max(minY, dragStartCenter.y + t.y))
            panel.center = CGPoint(x: nx, y: ny)
        default:
            break
        }
    }
}

// MARK: - Left Rail Navigation Button

@MainActor
private final class KTDashRailButton: UIControl {
    private let indicator = UIView()
    private let iconBox = UIView()
    private let iconView = UIImageView()
    private let titleLbl = UILabel()
    private let subLbl = UILabel()

    init(title: String, subtitle: String, symbol: String) {
        super.init(frame: .zero)
        layer.cornerRadius = 11
        layer.borderWidth = 1.0

        indicator.layer.cornerRadius = 2
        indicator.backgroundColor = KTDashTheme.cyan
        addSubview(indicator)

        iconBox.layer.cornerRadius = 8
        addSubview(iconBox)

        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 12, weight: .bold)
            iconView.image = UIImage(systemName: symbol, withConfiguration: cfg)
        }
        iconView.contentMode = .scaleAspectFit
        iconBox.addSubview(iconView)

        titleLbl.text = title
        titleLbl.font = .systemFont(ofSize: 11.5, weight: .bold)
        addSubview(titleLbl)

        subLbl.text = subtitle
        subLbl.font = .systemFont(ofSize: 9.2, weight: .medium)
        addSubview(subLbl)

        setSelectedState(false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        indicator.frame = CGRect(x: 3, y: 10, width: 3.5, height: max(12, h - 20))
        let boxS: CGFloat = min(28, h - 14)
        iconBox.frame = CGRect(x: 10, y: (h - boxS) * 0.5, width: boxS, height: boxS)
        iconView.frame = iconBox.bounds.insetBy(dx: 5, dy: 5)

        let tx = iconBox.frame.maxX + 7
        let tw = max(30, w - tx - 6)
        titleLbl.frame = CGRect(x: tx, y: max(4, (h - 26) * 0.5), width: tw, height: 14)
        subLbl.frame = CGRect(x: tx, y: titleLbl.frame.maxY + 1, width: tw, height: 12)
    }

    func setSelectedState(_ selected: Bool) {
        indicator.isHidden = !selected
        if selected {
            backgroundColor = KTDashTheme.cardElevated
            layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.75).cgColor
            iconBox.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.20)
            iconView.tintColor = KTDashTheme.cyan
            titleLbl.textColor = KTDashTheme.textPrimary
            subLbl.textColor = KTDashTheme.cyan.withAlphaComponent(0.92)
        } else {
            backgroundColor = UIColor(red: 0.043, green: 0.063, blue: 0.133, alpha: 0.55)
            layer.borderColor = KTDashTheme.border.withAlphaComponent(0.35).cgColor
            iconBox.backgroundColor = UIColor(red: 0.075, green: 0.106, blue: 0.200, alpha: 0.85)
            iconView.tintColor = KTDashTheme.textSecondary
            titleLbl.textColor = UIColor(red: 0.78, green: 0.84, blue: 0.94, alpha: 1.0)
            subLbl.textColor = KTDashTheme.textSecondary.withAlphaComponent(0.78)
        }
    }
}

// MARK: - License & Device Info Card (MAIN Tab)

@MainActor
private final class KTLicenseHeroCard: UIView {
    private let gradBg = CAGradientLayer()
    private let headerTitle = UILabel()
    private let statePill = UILabel()
    private let remainingTitle = UILabel()
    private let remainingValue = UILabel()
    private let expiryLabel = UILabel()
    private let progressTrack = UIView()
    private let progressFill = UIView()
    private let keyRow = UIView()
    private let keyLbl = UILabel()
    private let revealBtn = UIButton(type: .system)
    private let copyKeyBtn = UIButton(type: .system)
    private let devRow = UIView()
    private let devLbl = UILabel()
    private let copyDevBtn = UIButton(type: .system)

    private var revealFullKey = false
    private var copiedKeyUntil: TimeInterval = 0
    private var copiedDevUntil: TimeInterval = 0

    init(width: CGFloat) {
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 158))
        layer.cornerRadius = 15
        layer.borderWidth = 1.15
        layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.55).cgColor
        layer.masksToBounds = true

        gradBg.startPoint = CGPoint(x: 0, y: 0)
        gradBg.endPoint = CGPoint(x: 1, y: 1)
        gradBg.colors = [
            UIColor(red: 0.063, green: 0.118, blue: 0.247, alpha: 0.98).cgColor,
            UIColor(red: 0.094, green: 0.098, blue: 0.235, alpha: 0.98).cgColor,
        ]
        layer.insertSublayer(gradBg, at: 0)

        headerTitle.text = "THÔNG TIN KEY & THIẾT BỊ"
        headerTitle.font = .systemFont(ofSize: 10.5, weight: .bold)
        headerTitle.textColor = KTDashTheme.cyan
        addSubview(headerTitle)

        statePill.font = .systemFont(ofSize: 9.5, weight: .bold)
        statePill.textAlignment = .center
        statePill.layer.cornerRadius = 6
        statePill.layer.masksToBounds = true
        statePill.layer.borderWidth = 0.8
        addSubview(statePill)

        remainingTitle.text = "Thời gian còn lại:"
        remainingTitle.font = .systemFont(ofSize: 11.5, weight: .medium)
        remainingTitle.textColor = KTDashTheme.textSecondary
        addSubview(remainingTitle)

        remainingValue.font = .monospacedDigitSystemFont(ofSize: 15, weight: .heavy)
        remainingValue.textColor = KTDashTheme.textPrimary
        addSubview(remainingValue)

        expiryLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        expiryLabel.textColor = KTDashTheme.textSecondary
        expiryLabel.textAlignment = .right
        addSubview(expiryLabel)

        progressTrack.backgroundColor = UIColor(red: 0.039, green: 0.059, blue: 0.133, alpha: 1.0)
        progressTrack.layer.cornerRadius = 3
        progressTrack.layer.masksToBounds = true
        addSubview(progressTrack)

        progressFill.backgroundColor = KTDashTheme.emerald
        progressFill.layer.cornerRadius = 3
        progressTrack.addSubview(progressFill)

        setupInfoRow(keyRow, label: keyLbl, copyBtn: copyKeyBtn, action: #selector(copyKeyTapped))
        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            revealBtn.setImage(UIImage(systemName: "eye.fill", withConfiguration: cfg), for: .normal)
        } else {
            revealBtn.setTitle("Hiện", for: .normal)
        }
        revealBtn.tintColor = KTDashTheme.textSecondary
        revealBtn.addTarget(self, action: #selector(toggleRevealKey), for: .touchUpInside)
        keyRow.addSubview(revealBtn)
        addSubview(keyRow)

        setupInfoRow(devRow, label: devLbl, copyBtn: copyDevBtn, action: #selector(copyDevTapped))
        addSubview(devRow)

        layoutInternal()
        refreshCountdown()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setupInfoRow(_ box: UIView, label: UILabel, copyBtn: UIButton, action: Selector) {
        box.backgroundColor = UIColor(red: 0.039, green: 0.059, blue: 0.125, alpha: 0.88)
        box.layer.cornerRadius = 9
        box.layer.borderWidth = 0.8
        box.layer.borderColor = KTDashTheme.border.withAlphaComponent(0.75).cgColor

        label.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        label.textColor = KTDashTheme.textPrimary
        label.lineBreakMode = .byTruncatingMiddle
        box.addSubview(label)

        copyBtn.titleLabel?.font = .systemFont(ofSize: 10, weight: .bold)
        copyBtn.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.16)
        copyBtn.setTitleColor(KTDashTheme.cyan, for: .normal)
        copyBtn.layer.cornerRadius = 6
        copyBtn.layer.borderWidth = 0.8
        copyBtn.layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.45).cgColor
        copyBtn.addTarget(self, action: action, for: .touchUpInside)
        box.addSubview(copyBtn)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        gradBg.frame = bounds
        layoutInternal()
    }

    private func layoutInternal() {
        let w = bounds.width
        let pad: CGFloat = 12
        let innerW = max(120, w - pad * 2)

        headerTitle.frame = CGRect(x: pad, y: 10, width: innerW - 102, height: 15)
        statePill.frame = CGRect(x: w - pad - 96, y: 8, width: 96, height: 19)

        remainingTitle.frame = CGRect(x: pad, y: 31, width: 112, height: 16)
        expiryLabel.frame = CGRect(x: pad + 112, y: 31, width: max(60, innerW - 112), height: 16)
        remainingValue.frame = CGRect(x: pad, y: 49, width: innerW, height: 20)

        progressTrack.frame = CGRect(x: pad, y: 74, width: innerW, height: 6)

        keyRow.frame = CGRect(x: pad, y: 88, width: innerW, height: 29)
        copyKeyBtn.frame = CGRect(x: innerW - 68, y: 4, width: 63, height: 21)
        revealBtn.frame = CGRect(x: copyKeyBtn.frame.minX - 28, y: 4, width: 24, height: 21)
        keyLbl.frame = CGRect(x: 9, y: 4, width: max(50, revealBtn.frame.minX - 13), height: 21)

        devRow.frame = CGRect(x: pad, y: 122, width: innerW, height: 29)
        copyDevBtn.frame = CGRect(x: innerW - 68, y: 4, width: 63, height: 21)
        devLbl.frame = CGRect(x: 9, y: 4, width: max(50, copyDevBtn.frame.minX - 13), height: 21)
    }

    private static let expiryDateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm • dd/MM/yyyy"
        return fmt
    }()

    func refreshCountdown() {
        let now = Date().timeIntervalSince1970
        let snap = KeyAuthGate.currentLicenseSnapshot()

        let keyRaw = (snap?.key.isEmpty == false) ? snap!.key : "Chưa có key"
        let devRaw = (snap?.deviceID.isEmpty == false) ? snap!.deviceID : "N/A"
        let expiresAt = snap?.expiresAt ?? 0
        let issuedAt = snap?.issuedAt ?? 0

        if expiresAt > 0 {
            let rem = max(0, expiresAt - now)
            remainingValue.text = KTDashboardView.formatFullRemaining(rem)

            expiryLabel.text = "HSD: \(Self.expiryDateFormatter.string(from: Date(timeIntervalSince1970: expiresAt)))"

            let isExpired = rem <= 0
            let isLow = !isExpired && rem < 3600
            let accent = isExpired ? KTDashTheme.rose : (isLow ? KTDashTheme.amber : KTDashTheme.emerald)
            statePill.text = isExpired ? "HẾT HẠN" : "HOẠT ĐỘNG"
            statePill.textColor = accent
            statePill.backgroundColor = accent.withAlphaComponent(0.18)
            statePill.layer.borderColor = accent.withAlphaComponent(0.60).cgColor
            progressFill.backgroundColor = accent

            let span = max(60, expiresAt - issuedAt)
            let ratio: CGFloat = (issuedAt > 0 && expiresAt > issuedAt) ? CGFloat(min(1.0, max(0.04, rem / span))) : 1.0
            progressFill.frame = CGRect(x: 0, y: 0, width: max(8, progressTrack.bounds.width * ratio), height: progressTrack.bounds.height)
        } else {
            remainingValue.text = "Đang hoạt động (Offline Cache)"
            expiryLabel.text = "HSD: Đang đồng bộ"
            statePill.text = "ĐÃ MỞ KHÓA"
            statePill.textColor = KTDashTheme.cyan
            statePill.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.18)
            statePill.layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.60).cgColor
            progressFill.backgroundColor = KTDashTheme.cyan
            progressFill.frame = CGRect(x: 0, y: 0, width: progressTrack.bounds.width, height: progressTrack.bounds.height)
        }

        let shownKey: String
        if revealFullKey || keyRaw.count <= 10 || keyRaw == "Chưa có key" {
            shownKey = keyRaw
        } else {
            shownKey = "\(keyRaw.prefix(5))••••\(keyRaw.suffix(5))"
        }
        keyLbl.text = "Key: \(shownKey)"
        devLbl.text = "ID Máy: \(devRaw)"

        copyKeyBtn.setTitle(now < copiedKeyUntil ? "Đã chép ✓" : "Chép Key", for: .normal)
        copyDevBtn.setTitle(now < copiedDevUntil ? "Đã chép ✓" : "Chép ID", for: .normal)
    }

    @objc private func toggleRevealKey() {
        revealFullKey.toggle()
        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            let imgName = revealFullKey ? "eye.slash.fill" : "eye.fill"
            revealBtn.setImage(UIImage(systemName: imgName, withConfiguration: cfg), for: .normal)
        }
        refreshCountdown()
    }

    @objc private func copyKeyTapped() {
        guard let k = KeyAuthGate.currentLicenseSnapshot()?.key, !k.isEmpty else { return }
        UIPasteboard.general.string = k
        copiedKeyUntil = Date().timeIntervalSince1970 + 1.6
        refreshCountdown()
    }

    @objc private func copyDevTapped() {
        let d = KeyAuthGate.currentLicenseSnapshot()?.deviceID ?? KeychainStore.getOrCreateDeviceID()
        guard !d.isEmpty else { return }
        UIPasteboard.general.string = d
        copiedDevUntil = Date().timeIntervalSince1970 + 1.6
        refreshCountdown()
    }
}

// MARK: - Section Headers & Notes

@MainActor
private final class KTDashSectionHeader: UIView {
    init(title: String, width: CGFloat) {
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 22))
        let pill = UIView(frame: CGRect(x: 0, y: 4, width: 3.5, height: 14))
        pill.backgroundColor = KTDashTheme.cyan
        pill.layer.cornerRadius = 1.75
        addSubview(pill)

        let lbl = UILabel(frame: CGRect(x: 10, y: 1, width: max(80, width - 10), height: 20))
        lbl.text = title
        lbl.font = .systemFont(ofSize: 10.5, weight: .bold)
        lbl.textColor = UIColor(red: 0.56, green: 0.78, blue: 0.98, alpha: 1.0)
        addSubview(lbl)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

@MainActor
private final class KTDashNoteCard: UIView {
    init(text: String, isWarning: Bool, width: CGFloat) {
        let accent = isWarning ? KTDashTheme.amber : KTDashTheme.cyan
        let pad: CGFloat = 11
        let textX: CGFloat = 34
        let textW = max(80, width - textX - pad)

        let lbl = UILabel()
        lbl.numberOfLines = 0
        lbl.font = .systemFont(ofSize: 11.2, weight: .medium)
        lbl.text = text
        lbl.textColor = isWarning
            ? UIColor(red: 0.996, green: 0.890, blue: 0.663, alpha: 1.0)
            : UIColor(red: 0.816, green: 0.933, blue: 1.000, alpha: 1.0)
        let fit = lbl.sizeThatFits(CGSize(width: textW, height: 400))
        let cardH = max(38, ceil(fit.height) + 16)

        super.init(frame: CGRect(x: 0, y: 0, width: width, height: cardH))
        backgroundColor = accent.withAlphaComponent(isWarning ? 0.12 : 0.10)
        layer.cornerRadius = 11
        layer.borderWidth = 1.0
        layer.borderColor = accent.withAlphaComponent(0.45).cgColor

        let bar = UIView(frame: CGRect(x: 0, y: 8, width: 3.5, height: max(12, cardH - 16)))
        bar.backgroundColor = accent
        bar.layer.cornerRadius = 1.75
        addSubview(bar)

        let icon = UIImageView(frame: CGRect(x: 11, y: (cardH - 16) * 0.5, width: 16, height: 16))
        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
            let sym = isWarning ? "exclamationmark.triangle.fill" : "hand.tap.fill"
            icon.image = UIImage(systemName: sym, withConfiguration: cfg)
                ?? UIImage(systemName: "info.circle.fill", withConfiguration: cfg)
        }
        icon.contentMode = .scaleAspectFit
        icon.tintColor = accent
        addSubview(icon)

        lbl.frame = CGRect(x: textX, y: 8, width: textW, height: cardH - 16)
        addSubview(lbl)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

// MARK: - Animated Pill Switch

@MainActor
private final class KTPillSwitchView: UIView {
    private let thumb = UIView()
    private var isOn = false

    override init(frame: CGRect) {
        super.init(frame: CGRect(x: 0, y: 0, width: 46, height: 26))
        layer.cornerRadius = 13
        layer.borderWidth = 1.0
        isUserInteractionEnabled = false

        thumb.frame = CGRect(x: 3, y: 3, width: 20, height: 20)
        thumb.layer.cornerRadius = 10
        thumb.backgroundColor = .white
        thumb.layer.shadowColor = UIColor.black.cgColor
        thumb.layer.shadowOpacity = 0.28
        thumb.layer.shadowRadius = 3
        thumb.layer.shadowOffset = CGSize(width: 0, height: 1)
        addSubview(thumb)

        setOn(false, animated: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func setOn(_ on: Bool, animated: Bool) {
        isOn = on
        let updates = {
            if on {
                self.backgroundColor = KTDashTheme.cyan
                self.layer.borderColor = KTDashTheme.cyan.cgColor
                self.thumb.frame.origin.x = self.bounds.width - 23
            } else {
                self.backgroundColor = UIColor(red: 0.13, green: 0.17, blue: 0.30, alpha: 1.0)
                self.layer.borderColor = KTDashTheme.border.cgColor
                self.thumb.frame.origin.x = 3
            }
        }
        if animated {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.curveEaseOut], animations: updates)
        } else {
            updates()
        }
    }
}

// MARK: - Toggle Card (Proxied to Native TDRow)

@MainActor
private final class KTDashToggleCard: UIControl, KTDashSyncable {
    private weak var nativeRow: UIView?
    private let iconBox = UIView()
    private let iconView = UIImageView()
    private let titleLbl = UILabel()
    private let detailLbl = UILabel()
    private let toggleSwitch = KTPillSwitchView()
    private var lastOn = false

    init(nativeRow: UIView, width: CGFloat) {
        self.nativeRow = nativeRow
        let detail = (TDMenuThemeStyler.optionalView(nativeRow, key: "detail") as? UILabel)?.text ?? ""
        let h: CGFloat = detail.isEmpty ? 48 : 56
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: h))

        layer.cornerRadius = 13
        layer.borderWidth = 1.0

        iconBox.layer.cornerRadius = 9
        iconBox.isUserInteractionEnabled = false
        addSubview(iconBox)

        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        iconBox.addSubview(iconView)

        titleLbl.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLbl.textColor = KTDashTheme.textPrimary
        titleLbl.isUserInteractionEnabled = false
        addSubview(titleLbl)

        detailLbl.font = .systemFont(ofSize: 10.5, weight: .regular)
        detailLbl.textColor = KTDashTheme.textSecondary
        detailLbl.isUserInteractionEnabled = false
        addSubview(detailLbl)

        addSubview(toggleSwitch)

        addTarget(self, action: #selector(handlePress), for: .touchUpInside)
        syncFromNative(animated: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height

        iconBox.frame = CGRect(x: 11, y: (h - 32) * 0.5, width: 32, height: 32)
        iconView.frame = iconBox.bounds.insetBy(dx: 7, dy: 7)

        toggleSwitch.frame = CGRect(x: w - 58, y: (h - 26) * 0.5, width: 46, height: 26)

        let textX: CGFloat = 52
        let textW = max(60, toggleSwitch.frame.minX - textX - 10)
        if (detailLbl.text ?? "").isEmpty {
            titleLbl.frame = CGRect(x: textX, y: (h - 18) * 0.5, width: textW, height: 18)
            detailLbl.frame = .zero
        } else {
            titleLbl.frame = CGRect(x: textX, y: max(6, (h - 32) * 0.5), width: textW, height: 17)
            detailLbl.frame = CGRect(x: textX, y: titleLbl.frame.maxY + 2, width: textW, height: 14)
        }
    }

    func syncFromNative() {
        syncFromNative(animated: true)
    }

    private func syncFromNative(animated: Bool) {
        guard let row = nativeRow else { return }
        let t = (TDMenuThemeStyler.optionalView(row, key: "title") as? UILabel)?.text ?? ""
        let d = (TDMenuThemeStyler.optionalView(row, key: "detail") as? UILabel)?.text ?? ""
        let b = ((TDMenuThemeStyler.optionalView(row, key: "badge") as? UILabel)?.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let isOn = (b == "BẬT" || b == "ON" || b == "ACTIVE")

        titleLbl.text = t
        detailLbl.text = d
        if iconView.image == nil {
            if let nativeImg = (TDMenuThemeStyler.optionalView(row, key: "icon") as? UIImageView)?.image {
                iconView.image = nativeImg.withRenderingMode(.alwaysTemplate)
            } else {
                iconView.image = KTIconMapper.symbol(for: t)
            }
        }

        if animated && isOn != lastOn {
            toggleSwitch.setOn(isOn, animated: true)
        } else if !animated {
            toggleSwitch.setOn(isOn, animated: false)
        }
        lastOn = isOn

        if isOn {
            backgroundColor = KTDashTheme.cardElevated
            layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.58).cgColor
            iconBox.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.18)
            iconView.tintColor = KTDashTheme.cyan
        } else {
            backgroundColor = KTDashTheme.cardBg
            layer.borderColor = KTDashTheme.border.withAlphaComponent(0.85).cgColor
            iconBox.backgroundColor = UIColor(red: 0.047, green: 0.071, blue: 0.145, alpha: 0.90)
            iconView.tintColor = KTDashTheme.textSecondary
        }
    }

    @objc private func handlePress() {
        guard let row = nativeRow else { return }
        UIView.animate(withDuration: 0.08, animations: {
            self.transform = CGAffineTransform(scaleX: 0.985, y: 0.985)
        }) { _ in
            UIView.animate(withDuration: 0.12) { self.transform = .identity }
        }
        let sel = NSSelectorFromString("pressed")
        if row.responds(to: sel) {
            _ = row.perform(sel)
        } else if let ctrl = row as? UIControl {
            ctrl.sendActions(for: .touchUpInside)
        }
        syncFromNative(animated: true)
    }
}

// MARK: - Custom Toggle Card (Fix3Y & FullSlot)

@MainActor
private final class KTDashCustomToggleCard: UIControl, KTDashSyncable {
    private let getter: () -> Bool
    private let setter: (Bool) -> Void
    private let accent: UIColor
    private let iconBox = UIView()
    private let iconView = UIImageView()
    private let titleLbl = UILabel()
    private let detailLbl = UILabel()
    private let toggleSwitch = KTPillSwitchView()
    private var lastOn = false

    init(
        title: String,
        subtitle: String,
        symbol: String,
        accent: UIColor,
        width: CGFloat,
        getter: @escaping () -> Bool,
        setter: @escaping (Bool) -> Void
    ) {
        self.getter = getter
        self.setter = setter
        self.accent = accent
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 54))

        layer.cornerRadius = 13
        layer.borderWidth = 1.0

        iconBox.layer.cornerRadius = 9
        iconBox.isUserInteractionEnabled = false
        addSubview(iconBox)

        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 13, weight: .bold)
            iconView.image = UIImage(systemName: symbol, withConfiguration: cfg)
        }
        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        iconBox.addSubview(iconView)

        titleLbl.text = title
        titleLbl.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLbl.textColor = KTDashTheme.textPrimary
        titleLbl.isUserInteractionEnabled = false
        addSubview(titleLbl)

        detailLbl.text = subtitle
        detailLbl.font = .systemFont(ofSize: 10.5, weight: .regular)
        detailLbl.textColor = KTDashTheme.textSecondary
        detailLbl.isUserInteractionEnabled = false
        addSubview(detailLbl)

        addSubview(toggleSwitch)

        addTarget(self, action: #selector(handlePress), for: .touchUpInside)
        syncState(getter(), animated: false)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        iconBox.frame = CGRect(x: 11, y: (h - 32) * 0.5, width: 32, height: 32)
        iconView.frame = iconBox.bounds.insetBy(dx: 7, dy: 7)
        toggleSwitch.frame = CGRect(x: w - 58, y: (h - 26) * 0.5, width: 46, height: 26)

        let textX: CGFloat = 52
        let textW = max(60, toggleSwitch.frame.minX - textX - 10)
        titleLbl.frame = CGRect(x: textX, y: max(6, (h - 32) * 0.5), width: textW, height: 17)
        detailLbl.frame = CGRect(x: textX, y: titleLbl.frame.maxY + 2, width: textW, height: 14)
    }

    func syncFromNative() {
        syncState(getter(), animated: true)
    }

    private func syncState(_ on: Bool, animated: Bool) {
        if animated && on != lastOn {
            toggleSwitch.setOn(on, animated: true)
        } else if !animated {
            toggleSwitch.setOn(on, animated: false)
        }
        lastOn = on
        if on {
            backgroundColor = KTDashTheme.cardElevated
            layer.borderColor = accent.withAlphaComponent(0.62).cgColor
            iconBox.backgroundColor = accent.withAlphaComponent(0.18)
            iconView.tintColor = accent
        } else {
            backgroundColor = KTDashTheme.cardBg
            layer.borderColor = KTDashTheme.border.withAlphaComponent(0.85).cgColor
            iconBox.backgroundColor = UIColor(red: 0.047, green: 0.071, blue: 0.145, alpha: 0.90)
            iconView.tintColor = KTDashTheme.textSecondary
        }
    }

    @objc private func handlePress() {
        let next = !getter()
        setter(next)
        syncState(next, animated: true)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
}

// MARK: - Action / Picker / Info Card

@MainActor
private final class KTDashActionCard: UIControl, KTDashSyncable {
    private weak var nativeRow: UIView?
    private weak var menuVC: UIViewController?
    private let iconBox = UIView()
    private let iconView = UIImageView()
    private let titleLbl = UILabel()
    private let detailLbl = UILabel()
    private let valuePill = UILabel()
    private let chevron = UIImageView()

    init(nativeRow: UIView, menuVC: UIViewController, width: CGFloat, fallbackTitle: String, fallbackDetail: String) {
        self.nativeRow = nativeRow
        self.menuVC = menuVC
        let hasDetail = !fallbackDetail.isEmpty
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: hasDetail ? 56 : 48))

        backgroundColor = KTDashTheme.cardBg
        layer.cornerRadius = 13
        layer.borderWidth = 1.0
        layer.borderColor = KTDashTheme.border.withAlphaComponent(0.85).cgColor

        iconBox.layer.cornerRadius = 9
        iconBox.isUserInteractionEnabled = false
        addSubview(iconBox)

        iconView.contentMode = .scaleAspectFit
        iconView.isUserInteractionEnabled = false
        iconBox.addSubview(iconView)

        titleLbl.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLbl.textColor = KTDashTheme.textPrimary
        titleLbl.isUserInteractionEnabled = false
        addSubview(titleLbl)

        detailLbl.font = .systemFont(ofSize: 10.5, weight: .regular)
        detailLbl.textColor = KTDashTheme.textSecondary
        detailLbl.isUserInteractionEnabled = false
        addSubview(detailLbl)

        valuePill.font = .systemFont(ofSize: 10.5, weight: .semibold)
        valuePill.textAlignment = .center
        valuePill.layer.cornerRadius = 7
        valuePill.layer.masksToBounds = true
        valuePill.layer.borderWidth = 0.8
        valuePill.isUserInteractionEnabled = false
        addSubview(valuePill)

        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
            chevron.image = UIImage(systemName: "chevron.right", withConfiguration: cfg)
        }
        chevron.contentMode = .scaleAspectFit
        chevron.tintColor = KTDashTheme.textSecondary
        chevron.isUserInteractionEnabled = false
        addSubview(chevron)

        addTarget(self, action: #selector(handlePress), for: .touchUpInside)
        syncFromNative()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height

        iconBox.frame = CGRect(x: 11, y: (h - 32) * 0.5, width: 32, height: 32)
        iconView.frame = iconBox.bounds.insetBy(dx: 7, dy: 7)

        chevron.frame = CGRect(x: w - 22, y: (h - 14) * 0.5, width: 12, height: 14)

        var rightEdge = chevron.frame.minX - 6
        if !(valuePill.text ?? "").isEmpty {
            let maxPillW = min(132, w * 0.36)
            let fitW = min(maxPillW, max(44, valuePill.sizeThatFits(CGSize(width: maxPillW, height: 22)).width + 16))
            valuePill.isHidden = false
            valuePill.frame = CGRect(x: rightEdge - fitW, y: (h - 22) * 0.5, width: fitW, height: 22)
            rightEdge = valuePill.frame.minX - 8
        } else {
            valuePill.isHidden = true
            valuePill.frame = .zero
        }

        let textX: CGFloat = 52
        let textW = max(60, rightEdge - textX)
        if (detailLbl.text ?? "").isEmpty {
            titleLbl.frame = CGRect(x: textX, y: (h - 18) * 0.5, width: textW, height: 18)
            detailLbl.frame = .zero
        } else {
            titleLbl.frame = CGRect(x: textX, y: max(6, (h - 32) * 0.5), width: textW, height: 17)
            detailLbl.frame = CGRect(x: textX, y: titleLbl.frame.maxY + 2, width: textW, height: 14)
        }
    }

    func syncFromNative() {
        guard let row = nativeRow else { return }
        let t = (TDMenuThemeStyler.optionalView(row, key: "title") as? UILabel)?.text ?? ""
        let d = (TDMenuThemeStyler.optionalView(row, key: "detail") as? UILabel)?.text ?? ""
        let rawBadge = ((TDMenuThemeStyler.optionalView(row, key: "badge") as? UILabel)?.text ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        titleLbl.text = t
        detailLbl.text = d
        if iconView.image == nil {
            if let nativeImg = (TDMenuThemeStyler.optionalView(row, key: "icon") as? UIImageView)?.image {
                iconView.image = nativeImg.withRenderingMode(.alwaysTemplate)
            } else {
                iconView.image = KTIconMapper.symbol(for: t)
            }
        }

        let isDestructive = t.contains("Đăng Xuất") || t.contains("Gỡ mod")
        let rowAccent = isDestructive ? KTDashTheme.rose : KTDashTheme.indigo
        iconBox.backgroundColor = rowAccent.withAlphaComponent(0.16)
        iconView.tintColor = isDestructive ? KTDashTheme.rose : KTDashTheme.cyan

        let cleanedBadge = (rawBadge == "›" || rawBadge == "⌄") ? "" : rawBadge
        valuePill.text = cleanedBadge
        if !cleanedBadge.isEmpty {
            let hasSaved = cleanedBadge.contains("Đã lưu") || cleanedBadge.contains("ID") || cleanedBadge.contains("★")
            let pColor = hasSaved ? KTDashTheme.cyan : KTDashTheme.textSecondary
            valuePill.textColor = hasSaved ? KTDashTheme.textPrimary : KTDashTheme.textSecondary
            valuePill.backgroundColor = hasSaved ? KTDashTheme.cyan.withAlphaComponent(0.18) : UIColor(red: 0.11, green: 0.15, blue: 0.27, alpha: 0.92)
            valuePill.layer.borderColor = (hasSaved ? KTDashTheme.cyan : KTDashTheme.border).withAlphaComponent(0.55).cgColor
            chevron.tintColor = pColor
        }
        setNeedsLayout()
    }

    @objc private func handlePress() {
        guard let row = nativeRow else { return }
        UIView.animate(withDuration: 0.08, animations: {
            self.transform = CGAffineTransform(scaleX: 0.985, y: 0.985)
        }) { _ in
            UIView.animate(withDuration: 0.12) { self.transform = .identity }
        }
        let sel = NSSelectorFromString("pressed")
        if row.responds(to: sel) {
            _ = row.perform(sel)
        } else if let ctrl = row as? UIControl {
            ctrl.sendActions(for: .touchUpInside)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.syncFromNative()
        }
    }
}

// MARK: - Slider Card

@MainActor
private final class KTDashSliderCard: UIView, KTDashSyncable {
    private weak var nativeContainer: UIView?
    private weak var nativeSlider: UISlider?
    private let captionLbl = UILabel()
    private let valuePill = UILabel()
    private let slider = UISlider()

    init(nativeSliderView: UIView, width: CGFloat) {
        self.nativeContainer = nativeSliderView
        self.nativeSlider = TDMenuThemeStyler.optionalView(nativeSliderView, key: "slider") as? UISlider
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 68))

        backgroundColor = KTDashTheme.cardBg
        layer.cornerRadius = 13
        layer.borderWidth = 1.0
        layer.borderColor = KTDashTheme.border.withAlphaComponent(0.85).cgColor

        captionLbl.font = .systemFont(ofSize: 12.5, weight: .semibold)
        captionLbl.textColor = KTDashTheme.textPrimary
        addSubview(captionLbl)

        valuePill.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .bold)
        valuePill.textColor = KTDashTheme.cyan
        valuePill.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.14)
        valuePill.layer.cornerRadius = 7
        valuePill.layer.masksToBounds = true
        valuePill.layer.borderWidth = 0.8
        valuePill.layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.45).cgColor
        valuePill.textAlignment = .center
        addSubview(valuePill)

        slider.minimumTrackTintColor = KTDashTheme.cyan
        slider.maximumTrackTintColor = UIColor(red: 0.14, green: 0.20, blue: 0.36, alpha: 1.0)
        slider.thumbTintColor = .white
        slider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        addSubview(slider)

        syncFromNative()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let pad: CGFloat = 12
        let pillW: CGFloat = 78
        valuePill.frame = CGRect(x: w - pad - pillW, y: 9, width: pillW, height: 21)
        captionLbl.frame = CGRect(x: pad, y: 9, width: max(80, valuePill.frame.minX - pad - 8), height: 21)
        slider.frame = CGRect(x: pad, y: 34, width: max(80, w - pad * 2), height: 28)
    }

    func syncFromNative() {
        guard let container = nativeContainer, let src = nativeSlider else { return }
        captionLbl.text = (TDMenuThemeStyler.optionalView(container, key: "caption") as? UILabel)?.text ?? ""
        valuePill.text = (TDMenuThemeStyler.optionalView(container, key: "valueLabel") as? UILabel)?.text
            ?? String(format: "%.1f", src.value)
        slider.minimumValue = src.minimumValue
        slider.maximumValue = src.maximumValue
        if !slider.isTracking && abs(slider.value - src.value) > 0.0001 {
            slider.value = src.value
        }
    }

    @objc private func sliderChanged() {
        guard let container = nativeContainer, let src = nativeSlider else { return }
        src.value = slider.value
        let sel = NSSelectorFromString("change")
        if container.responds(to: sel) {
            _ = container.perform(sel)
        } else {
            src.sendActions(for: .valueChanged)
        }
        valuePill.text = (TDMenuThemeStyler.optionalView(container, key: "valueLabel") as? UILabel)?.text
            ?? String(format: "%.1f", slider.value)
    }
}

// MARK: - Segmented Control Card

@MainActor
private final class KTDashSegmentedCard: UIView, KTDashSyncable {
    private weak var nativeSeg: UISegmentedControl?
    private let seg: UISegmentedControl

    init(nativeSeg: UISegmentedControl, width: CGFloat) {
        self.nativeSeg = nativeSeg
        let items = (0..<nativeSeg.numberOfSegments).compactMap { nativeSeg.titleForSegment(at: $0) }
        self.seg = UISegmentedControl(items: items.isEmpty ? ["Tuỳ chọn 1", "Tuỳ chọn 2"] : items)
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 42))

        backgroundColor = KTDashTheme.cardBg
        layer.cornerRadius = 12
        layer.borderWidth = 1.0
        layer.borderColor = KTDashTheme.border.withAlphaComponent(0.85).cgColor

        seg.backgroundColor = KTDashTheme.railBg
        if #available(iOS 13.0, *) {
            seg.selectedSegmentTintColor = KTDashTheme.indigo
        }
        seg.setTitleTextAttributes([.foregroundColor: UIColor.white, .font: UIFont.systemFont(ofSize: 11.5, weight: .bold)], for: .selected)
        seg.setTitleTextAttributes([.foregroundColor: KTDashTheme.textSecondary, .font: UIFont.systemFont(ofSize: 11.5, weight: .semibold)], for: .normal)
        seg.addTarget(self, action: #selector(segChanged), for: .valueChanged)
        addSubview(seg)

        syncFromNative()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        seg.frame = bounds.insetBy(dx: 5, dy: 5)
    }

    func syncFromNative() {
        guard let nativeSeg else { return }
        if nativeSeg.selectedSegmentIndex >= 0 && nativeSeg.selectedSegmentIndex < seg.numberOfSegments {
            seg.selectedSegmentIndex = nativeSeg.selectedSegmentIndex
        }
    }

    @objc private func segChanged() {
        guard let nativeSeg else { return }
        nativeSeg.selectedSegmentIndex = seg.selectedSegmentIndex
        nativeSeg.sendActions(for: .valueChanged)
    }
}

// MARK: - TextField & Button Fallback Cards

@MainActor
private final class KTDashTextFieldCard: UIView, KTDashSyncable {
    private weak var nativeField: UITextField?
    private let field = UITextField()

    init(nativeField: UITextField, width: CGFloat) {
        self.nativeField = nativeField
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 46))

        backgroundColor = KTDashTheme.cardBg
        layer.cornerRadius = 12
        layer.borderWidth = 1.0
        layer.borderColor = KTDashTheme.border.withAlphaComponent(0.9).cgColor

        field.textColor = KTDashTheme.textPrimary
        field.font = .systemFont(ofSize: 13, weight: .medium)
        field.tintColor = KTDashTheme.cyan
        field.attributedPlaceholder = NSAttributedString(
            string: nativeField.placeholder ?? "Nhập nội dung…",
            attributes: [.foregroundColor: KTDashTheme.textSecondary]
        )
        field.addTarget(self, action: #selector(textChanged), for: .editingChanged)
        addSubview(field)
        syncFromNative()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        field.frame = bounds.insetBy(dx: 12, dy: 6)
    }

    func syncFromNative() {
        guard let nativeField, !field.isFirstResponder else { return }
        field.text = nativeField.text
    }

    @objc private func textChanged() {
        guard let nativeField else { return }
        nativeField.text = field.text
        nativeField.sendActions(for: .editingChanged)
    }
}

@MainActor
private final class KTDashButtonCard: UIButton, KTDashSyncable {
    private weak var nativeButton: UIButton?

    init(nativeButton: UIButton, width: CGFloat) {
        self.nativeButton = nativeButton
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 42))
        backgroundColor = UIColor(red: 0.082, green: 0.125, blue: 0.255, alpha: 0.96)
        layer.cornerRadius = 11
        layer.borderWidth = 1.0
        layer.borderColor = KTDashTheme.indigo.withAlphaComponent(0.65).cgColor
        titleLabel?.font = .systemFont(ofSize: 12.5, weight: .bold)
        setTitleColor(KTDashTheme.textPrimary, for: .normal)
        addTarget(self, action: #selector(pressed), for: .touchUpInside)
        syncFromNative()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func syncFromNative() {
        setTitle(nativeButton?.currentTitle ?? "Mở tuỳ chọn", for: .normal)
    }

    @objc private func pressed() {
        nativeButton?.sendActions(for: .touchUpInside)
    }
}

// MARK: - Equipment 2x4 Grid & Smooth Drag-and-Drop

@MainActor
private final class KTDashEquipmentTileView: UIView {
    let slotIndex: Int
    weak var nativeTile: UIView?
    var onTap: (() -> Void)?

    let dragHandle = UIView()
    private let rankBadge = UILabel()
    private let itemImage = UIImageView()
    private let nameLbl = UILabel()
    private let stateDot = UIView()
    private let dragHandleIcon = UIImageView()

    init(slotIndex: Int, nativeTile: UIView, frame: CGRect) {
        self.slotIndex = slotIndex
        self.nativeTile = nativeTile
        super.init(frame: frame)

        layer.cornerRadius = 13
        layer.borderWidth = 1.15
        isUserInteractionEnabled = true

        rankBadge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .heavy)
        rankBadge.textAlignment = .center
        rankBadge.layer.cornerRadius = 6
        rankBadge.layer.masksToBounds = true
        addSubview(rankBadge)

        dragHandle.layer.cornerRadius = 6
        dragHandle.layer.borderWidth = 0.85
        dragHandle.layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.55).cgColor
        dragHandle.backgroundColor = UIColor(red: 0.039, green: 0.071, blue: 0.157, alpha: 0.92)
        dragHandle.isUserInteractionEnabled = true
        addSubview(dragHandle)

        if #available(iOS 13.0, *) {
            let cfg = UIImage.SymbolConfiguration(pointSize: 10, weight: .bold)
            dragHandleIcon.image = UIImage(systemName: "line.3.horizontal", withConfiguration: cfg)
        }
        dragHandleIcon.contentMode = .scaleAspectFit
        dragHandleIcon.tintColor = KTDashTheme.cyan
        dragHandle.addSubview(dragHandleIcon)

        itemImage.contentMode = .scaleAspectFit
        itemImage.layer.cornerRadius = 8
        itemImage.layer.masksToBounds = true
        itemImage.backgroundColor = UIColor(red: 0.035, green: 0.055, blue: 0.118, alpha: 0.70)
        addSubview(itemImage)

        stateDot.layer.cornerRadius = 4
        addSubview(stateDot)

        nameLbl.font = .systemFont(ofSize: 10.5, weight: .semibold)
        nameLbl.textAlignment = .center
        nameLbl.numberOfLines = 2
        nameLbl.lineBreakMode = .byTruncatingTail
        nameLbl.adjustsFontSizeToFitWidth = true
        nameLbl.minimumScaleFactor = 0.78
        addSubview(nameLbl)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        addGestureRecognizer(tap)

        syncFromNative()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height

        rankBadge.frame = CGRect(x: 6, y: 6, width: 26, height: 17)
        dragHandle.frame = CGRect(x: w - 30, y: 5, width: 25, height: 20)
        dragHandleIcon.frame = dragHandle.bounds.insetBy(dx: 5, dy: 4)

        let imgS: CGFloat = min(34, max(24, h - 42))
        itemImage.frame = CGRect(x: (w - imgS) * 0.5, y: 23, width: imgS, height: imgS)
        stateDot.frame = CGRect(x: itemImage.frame.maxX - 4, y: itemImage.frame.minY - 2, width: 8, height: 8)
        nameLbl.frame = CGRect(x: 5, y: itemImage.frame.maxY + 3, width: max(30, w - 10), height: max(14, h - itemImage.frame.maxY - 6))
    }

    func syncFromNative() {
        guard let tile = nativeTile else { return }
        let enabled = (tile.accessibilityValue ?? "").localizedCaseInsensitiveContains("Bật")
        rankBadge.text = "#\(slotIndex + 1)"

        var foundImg: UIImage?
        var foundName = ""
        for sub in tile.subviews {
            if sub.accessibilityIdentifier == TDMenuThemeStyler.dragHandleID { continue }
            if let iv = sub as? UIImageView, iv.image != nil {
                foundImg = iv.image
            } else if let lbl = sub as? UILabel, let txt = lbl.text?.trimmingCharacters(in: .whitespacesAndNewlines), !txt.isEmpty {
                if txt == "✓" || txt == "×" || txt.hasPrefix("#") { continue }
                foundName = txt
            }
        }
        if let foundImg {
            itemImage.image = foundImg
        }
        if foundName.isEmpty, let al = tile.accessibilityLabel {
            let comps = al.components(separatedBy: ",")
            foundName = comps.count > 1 ? comps[1].trimmingCharacters(in: .whitespacesAndNewlines) : al
        }
        nameLbl.text = foundName.isEmpty ? "Trang bị \(slotIndex + 1)" : foundName

        if enabled {
            backgroundColor = UIColor(red: 0.067, green: 0.145, blue: 0.286, alpha: 0.98)
            layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.85).cgColor
            rankBadge.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.22)
            rankBadge.textColor = KTDashTheme.cyan
            nameLbl.textColor = KTDashTheme.textPrimary
            itemImage.alpha = 1.0
            stateDot.backgroundColor = KTDashTheme.emerald
        } else {
            backgroundColor = KTDashTheme.cardBg
            layer.borderColor = KTDashTheme.border.withAlphaComponent(0.65).cgColor
            rankBadge.backgroundColor = UIColor(red: 0.11, green: 0.15, blue: 0.27, alpha: 0.90)
            rankBadge.textColor = KTDashTheme.textSecondary
            nameLbl.textColor = KTDashTheme.textSecondary
            itemImage.alpha = 0.55
            stateDot.backgroundColor = UIColor(red: 0.35, green: 0.42, blue: 0.55, alpha: 0.85)
        }
    }

    @objc private func handleTap() {
        UIView.animate(withDuration: 0.08, animations: {
            self.transform = CGAffineTransform(scaleX: 0.95, y: 0.95)
        }) { _ in
            UIView.animate(withDuration: 0.12) { self.transform = .identity }
        }
        onTap?()
    }
}

@MainActor
private final class KTDashEquipmentGridView: UIView, KTDashSyncable {
    private weak var menuVC: UIViewController?
    private var tileViews: [KTDashEquipmentTileView] = []
    private var slotFrames: [CGRect] = []
    private let dragStateChanged: (Bool) -> Void

    private var isDragging = false
    private var fromIndex = 0
    private var targetIndex = 0
    private var grabOffset: CGPoint = .zero
    private var floatingView: UIView?
    private var placeholderView: UIView?
    private weak var activeTile: KTDashEquipmentTileView?

    init(
        nativeTiles: [UIView],
        menuVC: UIViewController,
        width: CGFloat,
        dragStateChanged: @escaping (Bool) -> Void
    ) {
        self.menuVC = menuVC
        self.dragStateChanged = dragStateChanged

        let cols = width >= 340 ? 4 : 2
        let gap: CGFloat = 8
        let cellW = floor((width - gap * CGFloat(cols - 1)) / CGFloat(cols))
        let cellH: CGFloat = cols == 4 ? 86 : 82
        let rows = Int(ceil(Double(max(1, nativeTiles.count)) / Double(cols)))
        let totalH = CGFloat(rows) * cellH + CGFloat(max(0, rows - 1)) * gap

        super.init(frame: CGRect(x: 0, y: 0, width: width, height: totalH))
        backgroundColor = .clear

        for (idx, native) in nativeTiles.enumerated() {
            let r = idx / cols
            let c = idx % cols
            let cellFrame = CGRect(
                x: CGFloat(c) * (cellW + gap),
                y: CGFloat(r) * (cellH + gap),
                width: cellW,
                height: cellH
            )
            slotFrames.append(cellFrame)

            let card = KTDashEquipmentTileView(slotIndex: idx, nativeTile: native, frame: cellFrame)
            card.onTap = { [weak self, weak native, weak menuVC] in
                guard let self, let native, let menuVC else { return }
                let sel = NSSelectorFromString("equipmentTapped:")
                if menuVC.responds(to: sel) {
                    _ = menuVC.perform(sel, with: native)
                } else if let ctrl = native as? UIControl {
                    ctrl.sendActions(for: .touchUpInside)
                }
                self.syncFromNative()
            }

            let lp = UILongPressGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
            lp.minimumPressDuration = 0.25
            lp.allowableMovement = 24
            card.addGestureRecognizer(lp)

            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDrag(_:)))
            card.dragHandle.addGestureRecognizer(pan)

            addSubview(card)
            tileViews.append(card)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func syncFromNative() {
        for tv in tileViews {
            tv.syncFromNative()
        }
    }

    @objc private func handleDrag(_ gr: UIGestureRecognizer) {
        guard tileViews.count >= 2, slotFrames.count == tileViews.count else { return }

        let sourceCard: KTDashEquipmentTileView?
        if let tv = gr.view as? KTDashEquipmentTileView {
            sourceCard = tv
        } else {
            sourceCard = gr.view?.superview as? KTDashEquipmentTileView
        }
        guard let card = sourceCard, let idx = tileViews.firstIndex(where: { $0 === card }) else { return }

        let pt = gr.location(in: self)

        switch gr.state {
        case .began:
            guard !isDragging else { return }
            isDragging = true
            dragStateChanged(true)
            fromIndex = idx
            targetIndex = idx
            activeTile = card

            let ph = UIView(frame: slotFrames[idx])
            ph.backgroundColor = KTDashTheme.cyan.withAlphaComponent(0.10)
            ph.layer.cornerRadius = 13
            ph.layer.borderWidth = 1.6
            ph.layer.borderColor = KTDashTheme.cyan.withAlphaComponent(0.85).cgColor
            insertSubview(ph, at: 0)
            placeholderView = ph

            let snap = card.snapshotView(afterScreenUpdates: false) ?? UIView(frame: card.frame)
            snap.frame = card.frame
            snap.layer.cornerRadius = 13
            snap.layer.borderWidth = 2.0
            snap.layer.borderColor = KTDashTheme.cyan.cgColor
            snap.layer.shadowColor = KTDashTheme.cyan.cgColor
            snap.layer.shadowOpacity = 0.60
            snap.layer.shadowRadius = 12
            snap.layer.shadowOffset = .zero
            addSubview(snap)
            floatingView = snap

            grabOffset = CGPoint(x: card.center.x - pt.x, y: card.center.y - pt.y)
            card.alpha = 0.08

            UIView.animate(withDuration: 0.12) {
                snap.transform = CGAffineTransform(scaleX: 1.07, y: 1.07)
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()

        case .changed:
            guard isDragging, let snap = floatingView else { return }
            let center = CGPoint(x: pt.x + grabOffset.x, y: pt.y + grabOffset.y)
            snap.center = center

            var best = targetIndex
            var bestDist = CGFloat.greatestFiniteMagnitude
            for (i, f) in slotFrames.enumerated() {
                let dx = center.x - f.midX
                let dy = center.y - f.midY
                let d2 = dx * dx + dy * dy
                if d2 < bestDist {
                    bestDist = d2
                    best = i
                }
            }
            if best != targetIndex {
                targetIndex = best
                animatePreview(from: fromIndex, to: best)
                UISelectionFeedbackGenerator().selectionChanged()
            }

        case .ended, .cancelled, .failed:
            guard isDragging else { return }
            isDragging = false
            dragStateChanged(false)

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

            UIView.animate(withDuration: 0.15, delay: 0, options: [.curveEaseOut]) {
                snap?.transform = .identity
                snap?.frame = destFrame
            } completion: { _ in
                snap?.removeFromSuperview()
                ph?.removeFromSuperview()
                orig?.alpha = 1.0
                if commit {
                    TDMenuThemeStyler.reorderEquipment(from: startFrom, to: finalIdx, on: vc, rebuild: true)
                } else {
                    for (i, tv) in self.tileViews.enumerated() where i < self.slotFrames.count {
                        tv.frame = self.slotFrames[i]
                    }
                }
            }

        default:
            break
        }
    }

    private func animatePreview(from oldIdx: Int, to newIdx: Int) {
        UIView.animate(withDuration: 0.20, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0.2, options: [.beginFromCurrentState]) {
            self.placeholderView?.frame = self.slotFrames[newIdx]
            for (i, tv) in self.tileViews.enumerated() where i != oldIdx && i < self.slotFrames.count {
                let slot: Int
                if oldIdx < newIdx && i > oldIdx && i <= newIdx {
                    slot = i - 1
                } else if oldIdx > newIdx && i >= newIdx && i < oldIdx {
                    slot = i + 1
                } else {
                    slot = i
                }
                tv.frame = self.slotFrames[slot]
            }
        }
    }
}

// MARK: - SF Symbol Icon Helper

@MainActor
private enum KTIconMapper {
    static func symbol(for title: String) -> UIImage? {
        guard #available(iOS 13.0, *) else { return nil }
        let lower = title.lowercased()
        let name: String
        if lower.contains("map") { name = "map.fill" }
        else if lower.contains("trận") { name = "chart.bar.doc.horizontal.fill" }
        else if lower.contains("cam") { name = "camera.aperture" }
        else if lower.contains("hồi chiêu") { name = "timer" }
        else if lower.contains("profile") { name = "person.crop.circle.badge.checkmark" }
        else if lower.contains("name") || lower.contains("tên") { name = "character.cursor.ibeam" }
        else if lower.contains("aim") || lower.contains("mục tiêu") { name = "scope" }
        else if lower.contains("tướng") || lower.contains("skin") { name = "sparkles" }
        else if lower.contains("thông báo") { name = "flame.fill" }
        else if lower.contains("nút") { name = "circle.grid.cross.fill" }
        else if lower.contains("lính") { name = "shield.fill" }
        else if lower.contains("vip") { name = "crown.fill" }
        else if lower.contains("rank") || lower.contains("top") { name = "trophy.fill" }
        else if lower.contains("file") || lower.contains("tệp") { name = "folder.fill" }
        else if lower.contains("gỡ") { name = "trash.fill" }
        else if lower.contains("sảnh") { name = "film.fill" }
        else if lower.contains("trừng") || lower.contains("bộc") || lower.contains("băng") || lower.contains("đổi đồ") { name = "bolt.fill" }
        else if lower.contains("mic") || lower.contains("giọng") { name = "mic.fill" }
        else if lower.contains("xuất") { name = "rectangle.portrait.and.arrow.right" }
        else if lower.contains("lịch sử") { name = "clock.arrow.circlepath" }
        else if lower.contains("github") { name = "link.circle.fill" }
        else { name = "slider.horizontal.3" }

        let cfg = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        return UIImage(systemName: name, withConfiguration: cfg)
    }
}
#endif
