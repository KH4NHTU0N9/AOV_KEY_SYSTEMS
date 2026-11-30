// ios-sdk/Sources/KTImGuiOverlay/KTImGuiOverlay.mm
#import "include/KTImGuiOverlay.h"
#import "KTGameBridge.h"
#import <TargetConditionals.h>

#if TARGET_OS_IPHONE && __has_include(<UIKit/UIKit.h>) && __has_include(<Metal/Metal.h>) && __has_include(<MetalKit/MetalKit.h>) && __has_include("imgui.h")
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import "KTImGuiFonts.hpp"
#include "imgui.h"
#include "imgui_impl_metal.h"

static NSString *const kPrefPosX = @"ktaov.bubble.x";
static NSString *const kPrefPosY = @"ktaov.bubble.y";
static NSString *const kPrefPillsX = @"ktaov.pills.x";
static NSString *const kPrefPillsY = @"ktaov.pills.y";
static NSString *const kPrefStreamProof = @"ktaov.streamproof";
static NSString *const kPrefShowPills = @"ktaov.show_pills";
static NSString *const kPrefShowPillAim = @"ktaov.pill.show_aim";
static NSString *const kPrefShowPillSell = @"ktaov.pill.show_sell";
static NSString *const kPrefAlpha = @"ktaov.panel_alpha";

@interface KTHideCaptureWrapper : UIView
@property (nonatomic, strong, nullable) UIView *protectedContainer;
- (void)setCaptureHidden:(BOOL)hidden;
@end

@interface KTSecurePassField : UITextField
@end

@implementation KTSecurePassField
- (BOOL)canBecomeFirstResponder { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self) ? nil : hit;
}
@end

@implementation KTHideCaptureWrapper {
    KTSecurePassField *_secureField;
    UIView *_normalContainer;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _normalContainer = [[UIView alloc] initWithFrame:self.bounds];
        _normalContainer.backgroundColor = [UIColor clearColor];
        _normalContainer.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:_normalContainer];
        _protectedContainer = _normalContainer;
    }
    return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return (hit == self || hit == _normalContainer) ? nil : hit;
}

- (void)setCaptureHidden:(BOOL)hidden {
    if (!hidden) {
        if (_secureField) {
            for (UIView *sub in [_protectedContainer.subviews copy]) {
                [_normalContainer addSubview:sub];
            }
            [_secureField removeFromSuperview];
            _secureField = nil;
        }
        _protectedContainer = _normalContainer;
        return;
    }

    if (!_secureField) {
        _secureField = [[KTSecurePassField alloc] initWithFrame:self.bounds];
        _secureField.secureTextEntry = YES;
        _secureField.backgroundColor = [UIColor clearColor];
        _secureField.userInteractionEnabled = YES;
        _secureField.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

        UIView *canvas = nil;
        for (UIView *sub in _secureField.subviews) {
            NSString *cls = NSStringFromClass([sub class]);
            if ([cls containsString:@"TextLayoutCanvas"] || [cls containsString:@"CanvasView"]) {
                canvas = sub;
                break;
            }
        }
        if (!canvas) {
            canvas = _secureField.subviews.firstObject;
        }
        if (canvas) {
            canvas.userInteractionEnabled = YES;
            [self addSubview:_secureField];
            for (UIView *sub in [_normalContainer.subviews copy]) {
                [canvas addSubview:sub];
            }
            _protectedContainer = canvas;
        } else {
            // Safe fallback to normal view when iOS changes private UITextField subviews
            _secureField = nil;
            _protectedContainer = _normalContainer;
        }
    }
}
@end

@interface KTImGuiCanvasView : MTKView <MTKViewDelegate>
@property (nonatomic, assign) BOOL menuOpen;
@property (nonatomic, assign) BOOL showQuickPills;
@property (nonatomic, assign) BOOL streamProofEnabled;
@property (nonatomic, assign) float panelAlpha;
@property (nonatomic, assign) CGRect activePanelRect;
@property (nonatomic, assign) CGRect activePillsRect;
@property (nonatomic, copy) NSString *serverURL;
@property (nonatomic, copy) NSString *licenseKey;
@property (nonatomic, copy) NSString *deviceID;
@property (nonatomic, assign) double expiresAt;
@property (nonatomic, copy, nullable) NSString *getKeyURL;
@property (nonatomic, copy) void (^onStreamProofToggled)(BOOL enabled);
@property (nonatomic, copy) void (^onMenuClosed)(void);
@end

@interface KTOverlayWindow : UIWindow
@property (nonatomic, weak) KTImGuiCanvasView *canvasView;
@property (nonatomic, weak) UIButton *floatingButton;
@end

@implementation KTOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.floatingButton && !self.floatingButton.hidden &&
        CGRectContainsPoint(CGRectInset(self.floatingButton.frame, -6, -6), point)) {
        return [super hitTest:point withEvent:event];
    }
    if (self.canvasView && !self.canvasView.hidden) {
        if (self.canvasView.menuOpen &&
            !CGRectIsEmpty(self.canvasView.activePanelRect) &&
            CGRectContainsPoint(self.canvasView.activePanelRect, point)) {
            return [super hitTest:point withEvent:event];
        }
        if (self.canvasView.showQuickPills &&
            !CGRectIsEmpty(self.canvasView.activePillsRect) &&
            CGRectContainsPoint(self.canvasView.activePillsRect, point)) {
            return [super hitTest:point withEvent:event];
        }
    }
    return nil;
}
@end

@implementation KTImGuiCanvasView {
    id<MTLCommandQueue> _commandQueue;
    ImGuiContext *_imguiCtx;
    int _selectedTab;
    BOOL _showPillAim;
    BOOL _showPillSell;
    BOOL _inBackground;
    double _lastFrameTime;
    double _copiedFeedbackUntil;
    float _lastSavedPillsX;
    float _lastSavedPillsY;
    BOOL _hasSavedPillsPos;
}

- (instancetype)initWithFrame:(CGRect)frame {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    self = [super initWithFrame:frame device:dev];
    if (self && dev) {
        self.delegate = self;
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.layer.opaque = NO;
        self.clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
        self.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        self.paused = YES;
        self.enableSetNeedsDisplay = NO;
        self.multipleTouchEnabled = YES;

        _commandQueue = [dev newCommandQueue];
        _imguiCtx = ImGui::CreateContext();
        ImGui::SetCurrentContext(_imguiCtx);

        ImGuiIO &io = ImGui::GetIO();
        io.IniFilename = nullptr;
        io.ConfigFlags |= ImGuiConfigFlags_IsTouchScreen;

        ImFontConfig fontCfg;
        fontCfg.FontDataOwnedByAtlas = false;
        io.Fonts->AddFontFromMemoryTTF(
            (void *)kBeVietnamProTTF,
            (int)kBeVietnamProTTFSize,
            15.5f,
            &fontCfg,
            io.Fonts->GetGlyphRangesVietnamese()
        );

        [self applyLiquidDarkTheme];
        ImGui_ImplMetal_Init(dev);

        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        _panelAlpha = [ud objectForKey:kPrefAlpha] ? [ud floatForKey:kPrefAlpha] : 0.92f;
        _showQuickPills = [ud boolForKey:kPrefShowPills];
        _streamProofEnabled = [ud boolForKey:kPrefStreamProof];
        _showPillAim = [ud objectForKey:kPrefShowPillAim] ? [ud boolForKey:kPrefShowPillAim] : YES;
        _showPillSell = [ud objectForKey:kPrefShowPillSell] ? [ud boolForKey:kPrefShowPillSell] : YES;
        _activePanelRect = CGRectZero;
        _activePillsRect = CGRectZero;
        _lastFrameTime = CACurrentMediaTime();
        _hasSavedPillsPos = ([ud objectForKey:kPrefPillsX] != nil && [ud objectForKey:kPrefPillsY] != nil);
        if (_hasSavedPillsPos) {
            _lastSavedPillsX = [ud floatForKey:kPrefPillsX];
            _lastSavedPillsY = [ud floatForKey:kPrefPillsY];
        } else {
            _lastSavedPillsX = 0.0f;
            _lastSavedPillsY = 0.0f;
        }
    }
    return self;
}

- (void)dealloc {
    if (_imguiCtx) {
        ImGui::SetCurrentContext(_imguiCtx);
        ImGui_ImplMetal_Shutdown();
        ImGui::DestroyContext(_imguiCtx);
        _imguiCtx = nullptr;
    }
}

- (void)applyLiquidDarkTheme {
    ImGui::StyleColorsDark();
    ImGuiStyle &style = ImGui::GetStyle();
    style.WindowRounding = 16.0f;
    style.ChildRounding = 12.0f;
    style.FrameRounding = 10.0f;
    style.GrabRounding = 10.0f;
    style.PopupRounding = 12.0f;
    style.ScrollbarRounding = 8.0f;
    style.WindowBorderSize = 1.2f;
    style.ChildBorderSize = 1.0f;
    style.WindowPadding = ImVec2(12.0f, 12.0f);
    style.FramePadding = ImVec2(10.0f, 7.0f);
    style.ItemSpacing = ImVec2(8.0f, 8.0f);
    style.ScrollbarSize = 8.0f;

    ImVec4 *c = style.Colors;
    c[ImGuiCol_WindowBg] = ImVec4(0.055f, 0.067f, 0.133f, 0.96f);
    c[ImGuiCol_ChildBg] = ImVec4(0.082f, 0.102f, 0.196f, 0.85f);
    c[ImGuiCol_Border] = ImVec4(0.30f, 0.45f, 0.96f, 0.40f);
    c[ImGuiCol_Separator] = ImVec4(0.28f, 0.40f, 0.85f, 0.30f);
    c[ImGuiCol_Text] = ImVec4(0.94f, 0.96f, 1.00f, 1.00f);
    c[ImGuiCol_TextDisabled] = ImVec4(0.55f, 0.62f, 0.78f, 1.00f);
    c[ImGuiCol_Button] = ImVec4(0.28f, 0.32f, 0.82f, 0.85f);
    c[ImGuiCol_ButtonHovered] = ImVec4(0.22f, 0.74f, 0.97f, 0.90f);
    c[ImGuiCol_ButtonActive] = ImVec4(0.18f, 0.65f, 0.90f, 1.00f);
    c[ImGuiCol_FrameBg] = ImVec4(0.11f, 0.14f, 0.26f, 0.95f);
    c[ImGuiCol_FrameBgHovered] = ImVec4(0.16f, 0.21f, 0.38f, 1.00f);
    c[ImGuiCol_SliderGrab] = ImVec4(0.22f, 0.74f, 0.97f, 1.00f);
    c[ImGuiCol_SliderGrabActive] = ImVec4(0.45f, 0.85f, 1.00f, 1.00f);
    c[ImGuiCol_CheckMark] = ImVec4(0.22f, 0.74f, 0.97f, 1.00f);
    c[ImGuiCol_Header] = ImVec4(0.22f, 0.30f, 0.65f, 0.55f);
    c[ImGuiCol_HeaderHovered] = ImVec4(0.22f, 0.74f, 0.97f, 0.35f);
    c[ImGuiCol_TableHeaderBg] = ImVec4(0.10f, 0.13f, 0.26f, 1.00f);
    c[ImGuiCol_TableRowBg] = ImVec4(0.06f, 0.08f, 0.16f, 0.50f);
    c[ImGuiCol_TableRowBgAlt] = ImVec4(0.09f, 0.11f, 0.22f, 0.50f);
}

- (void)updateRenderPauseState {
    BOOL shouldRun = (!_inBackground) && (_menuOpen || _showQuickPills);
    self.hidden = !shouldRun;
    self.paused = !shouldRun;
}

- (void)setMenuOpen:(BOOL)menuOpen {
    _menuOpen = menuOpen;
    if (!menuOpen) {
        _activePanelRect = CGRectZero;
    }
    [self updateRenderPauseState];
}

- (void)setShowQuickPills:(BOOL)showQuickPills {
    _showQuickPills = showQuickPills;
    if (!showQuickPills) {
        _activePillsRect = CGRectZero;
    }
    [self updateRenderPauseState];
}

- (void)setEnteredBackground:(BOOL)bg {
    _inBackground = bg;
    [self updateRenderPauseState];
}

#pragma mark - UITouch Mapping for Dear ImGui
- (void)dispatchTouch:(UITouch *)touch down:(BOOL)isDown hasDownValue:(BOOL)hasDownValue {
    if (!_imguiCtx) return;
    ImGui::SetCurrentContext(_imguiCtx);
    ImGuiIO &io = ImGui::GetIO();
    CGPoint pt = [touch locationInView:self];
    io.AddMousePosEvent((float)pt.x, (float)pt.y);
    if (hasDownValue) {
        io.AddMouseButtonEvent(0, isDown);
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    if (t) [self dispatchTouch:t down:YES hasDownValue:YES];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    if (t) [self dispatchTouch:t down:YES hasDownValue:NO];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    if (t) [self dispatchTouch:t down:NO hasDownValue:YES];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = touches.anyObject;
    if (t) [self dispatchTouch:t down:NO hasDownValue:YES];
}

static bool KTDrawToggleSwitch(const char *strId, const char *label, const char *subtitle, bool *val) {
    ImGui::PushID(strId);
    ImDrawList *dl = ImGui::GetWindowDrawList();
    ImVec2 pos = ImGui::GetCursorScreenPos();
    float availW = ImGui::GetContentRegionAvail().x;
    float rowH = (subtitle && subtitle[0] != '\0') ? 40.0f : 28.0f;

    bool pressed = ImGui::InvisibleButton("##sw", ImVec2(availW, rowH));
    if (pressed) {
        *val = !(*val);
    }
    bool hovered = ImGui::IsItemHovered();

    if (hovered) {
        dl->AddRectFilled(pos, ImVec2(pos.x + availW, pos.y + rowH), IM_COL32(56, 189, 248, 22), 8.0f);
    }

    dl->AddText(ImVec2(pos.x + 2.0f, pos.y + (subtitle && subtitle[0] ? 2.0f : 5.0f)),
                IM_COL32(238, 244, 255, 255), label);
    if (subtitle && subtitle[0] != '\0') {
        dl->AddText(ImVec2(pos.x + 2.0f, pos.y + 20.0f),
                    IM_COL32(142, 160, 198, 220), subtitle);
    }

    float swW = 40.0f;
    float swH = 22.0f;
    float swX = pos.x + availW - swW - 2.0f;
    float swY = pos.y + (rowH - swH) * 0.5f;

    ImU32 trackCol = *val ? IM_COL32(56, 189, 248, 235) : IM_COL32(42, 52, 88, 230);
    ImU32 borderCol = *val ? IM_COL32(125, 211, 252, 200) : IM_COL32(99, 102, 241, 110);
    dl->AddRectFilled(ImVec2(swX, swY), ImVec2(swX + swW, swY + swH), trackCol, swH * 0.5f);
    dl->AddRect(ImVec2(swX, swY), ImVec2(swX + swW, swY + swH), borderCol, swH * 0.5f, 0, 1.0f);

    float knobR = (swH - 6.0f) * 0.5f;
    float knobX = *val ? (swX + swW - knobR - 3.0f) : (swX + knobR + 3.0f);
    float knobY = swY + swH * 0.5f;
    dl->AddCircleFilled(ImVec2(knobX, knobY), knobR, IM_COL32(255, 255, 255, 255));

    ImGui::PopID();
    return pressed;
}

static bool KTDrawSidebarItem(const char *strId, const char *label, bool selected) {
    ImGui::PushID(strId);
    ImDrawList *dl = ImGui::GetWindowDrawList();
    ImVec2 pos = ImGui::GetCursorScreenPos();
    float w = ImGui::GetContentRegionAvail().x;
    float h = 34.0f;

    bool pressed = ImGui::InvisibleButton("##nav", ImVec2(w, h));
    bool hovered = ImGui::IsItemHovered();

    if (selected) {
        dl->AddRectFilled(pos, ImVec2(pos.x + w, pos.y + h), IM_COL32(56, 189, 248, 42), 9.0f);
        dl->AddRect(pos, ImVec2(pos.x + w, pos.y + h), IM_COL32(56, 189, 248, 120), 9.0f, 0, 1.0f);
        dl->AddRectFilled(ImVec2(pos.x + 2.0f, pos.y + 7.0f), ImVec2(pos.x + 5.5f, pos.y + h - 7.0f), IM_COL32(56, 189, 248, 255), 2.0f);
    } else if (hovered) {
        dl->AddRectFilled(pos, ImVec2(pos.x + w, pos.y + h), IM_COL32(99, 102, 241, 35), 9.0f);
    }

    ImU32 txtCol = selected ? IM_COL32(235, 248, 255, 255) : IM_COL32(168, 184, 218, 235);
    ImVec2 txtSz = ImGui::CalcTextSize(label);
    dl->AddText(ImVec2(pos.x + 12.0f, pos.y + (h - txtSz.y) * 0.5f), txtCol, label);

    ImGui::PopID();
    return pressed;
}

static void KTDrawBadge(const char *text, ImVec4 bg, ImVec4 fg) {
    ImGui::PushStyleColor(ImGuiCol_Button, bg);
    ImGui::PushStyleColor(ImGuiCol_ButtonHovered, bg);
    ImGui::PushStyleColor(ImGuiCol_ButtonActive, bg);
    ImGui::PushStyleColor(ImGuiCol_Text, fg);
    ImGui::PushStyleVar(ImGuiStyleVar_FramePadding, ImVec2(8.0f, 3.0f));
    ImGui::PushStyleVar(ImGuiStyleVar_FrameRounding, 99.0f);
    ImGui::Button(text);
    ImGui::PopStyleVar(2);
    ImGui::PopStyleColor(4);
}

#pragma mark - MTKViewDelegate
- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {}

- (void)drawInMTKView:(MTKView *)view {
    if (_inBackground || (!_menuOpen && !_showQuickPills)) {
        return;
    }
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
    if (!drawable || !rpd) return;

    id<MTLCommandBuffer> cmdBuf = [_commandQueue commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cmdBuf renderCommandEncoderWithDescriptor:rpd];

    ImGui::SetCurrentContext(_imguiCtx);
    ImGuiIO &io = ImGui::GetIO();
    CGSize bounds = self.bounds.size;
    CGFloat scale = self.contentScaleFactor > 0 ? self.contentScaleFactor : [UIScreen mainScreen].scale;
    io.DisplaySize = ImVec2((float)bounds.width, (float)bounds.height);
    io.DisplayFramebufferScale = ImVec2((float)scale, (float)scale);

    double now = CACurrentMediaTime();
    io.DeltaTime = (float)fmax(1.0 / 120.0, fmin(0.1, now - _lastFrameTime));
    _lastFrameTime = now;

    ImGui_ImplMetal_NewFrame(rpd);
    ImGui::NewFrame();

    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = self.safeAreaInsets;
    }

    if (_menuOpen) {
        CGFloat panelW = fmin(540.0, bounds.width - safe.left - safe.right - 20.0);
        CGFloat panelH = fmin(350.0, bounds.height - safe.top - safe.bottom - 20.0);
        ImGui::SetNextWindowSize(ImVec2((float)panelW, (float)panelH), ImGuiCond_FirstUseEver);
        ImGui::SetNextWindowPos(
            ImVec2((float)((bounds.width - panelW) * 0.5), (float)fmax(safe.top + 10.0, (bounds.height - panelH) * 0.5)),
            ImGuiCond_FirstUseEver
        );
        ImGui::SetNextWindowBgAlpha(_panelAlpha);

        bool openFlag = true;
        ImGuiWindowFlags winFlags = ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoCollapse | ImGuiWindowFlags_NoScrollbar | ImGuiWindowFlags_NoScrollWithMouse;
        if (ImGui::Begin("##KTAOVMetalWindow", &openFlag, winFlags)) {
            ImVec2 wPos = ImGui::GetWindowPos();
            ImVec2 wSize = ImGui::GetWindowSize();
            _activePanelRect = CGRectMake(wPos.x, wPos.y, wSize.x, wSize.y);

            double remain = fmax(0.0, _expiresAt - [[NSDate date] timeIntervalSince1970]);
            int hrs = (int)(remain / 3600.0);
            int mins = ((int)remain % 3600) / 60;

            // Left Sidebar
            float sidebarW = fmax(124.0f, fmin(148.0f, wSize.x * 0.28f));
            ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0.039f, 0.047f, 0.098f, 0.94f));
            ImGui::BeginChild("##KTSidebar", ImVec2(sidebarW, 0.0f), ImGuiChildFlags_Borders);
            {
                ImDrawList *sdl = ImGui::GetWindowDrawList();
                ImVec2 sp = ImGui::GetCursorScreenPos();
                sdl->AddCircleFilled(ImVec2(sp.x + 8.0f, sp.y + 10.0f), 4.5f, IM_COL32(56, 189, 248, 255));
                sdl->AddCircle(ImVec2(sp.x + 8.0f, sp.y + 10.0f), 7.0f, IM_COL32(56, 189, 248, 90), 16, 1.5f);
                ImGui::SetCursorPosX(ImGui::GetCursorPosX() + 18.0f);
                ImGui::TextColored(ImVec4(0.95f, 0.98f, 1.0f, 1.0f), "KT AOV");
                ImGui::SetCursorPosX(ImGui::GetCursorPosX() + 18.0f);
                ImGui::TextDisabled("Metal UI");
                ImGui::Spacing();
                ImGui::Separator();
                ImGui::Spacing();

                const char *tabs[] = {"Tổng quan", "Giao diện", "Tiện ích", "Bảo vệ (12)", "GameBridge"};
                for (int i = 0; i < 5; ++i) {
                    if (KTDrawSidebarItem(tabs[i], tabs[i], _selectedTab == i)) {
                        _selectedTab = i;
                    }
                }

                float remY = ImGui::GetContentRegionAvail().y;
                if (remY > 34.0f) {
                    ImGui::SetCursorPosY(ImGui::GetCursorPosY() + remY - 28.0f);
                }
                ImGui::Separator();
                ImGui::TextColored(ImVec4(0.22f, 0.74f, 0.97f, 0.95f), "Còn: %dg %dp", hrs, mins);
            }
            ImGui::EndChild();
            ImGui::PopStyleColor();

            ImGui::SameLine();

            // Right Content Column
            ImGui::BeginGroup();
            {
                // Top Header Bar inside Content
                const char *titles[] = {"Tổng quan & Bản quyền", "Giao diện & Hiệu ứng", "Tiện ích & Catalog", "Bảo vệ Telemetry (12)", "Thông tin GameBridge"};
                float headerRightX = ImGui::GetCursorPosX() + ImGui::GetContentRegionAvail().x;
                ImGui::TextColored(ImVec4(0.55f, 0.85f, 1.00f, 1.0f), "%s", titles[_selectedTab]);
                float closeBtnW = 28.0f;
                ImGui::SameLine();
                ImGui::SetCursorPosX(fmax(ImGui::GetCursorPosX(), headerRightX - closeBtnW));
                ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.18f, 0.20f, 0.36f, 0.85f));
                ImGui::PushStyleColor(ImGuiCol_ButtonHovered, ImVec4(0.85f, 0.25f, 0.35f, 0.95f));
                if (ImGui::Button("X", ImVec2(closeBtnW, 24.0f))) {
                    openFlag = false;
                }
                ImGui::PopStyleColor(2);
                ImGui::Separator();

                ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0.055f, 0.067f, 0.133f, 0.0f));
                ImGui::BeginChild("##KTContentScroll", ImVec2(0.0f, 0.0f), ImGuiChildFlags_None);
                {
                    if (_selectedTab == 0) {
                        ImGuiChildFlags cardFlags = ImGuiChildFlags_Borders | ImGuiChildFlags_AutoResizeY;
                        ImGui::BeginChild("##CardStatus", ImVec2(0.0f, 0.0f), cardFlags);
                        KTDrawBadge("ED25519 VERIFIED", ImVec4(0.08f, 0.35f, 0.30f, 0.9f), ImVec4(0.35f, 0.95f, 0.72f, 1.0f));
                        ImGui::SameLine();
                        KTDrawBadge("ARM64", ImVec4(0.18f, 0.22f, 0.52f, 0.9f), ImVec4(0.65f, 0.82f, 1.0f, 1.0f));
                        ImGui::Spacing();
                        ImGui::TextDisabled("Key kích hoạt");
                        ImGui::SameLine(108.0f);
                        ImGui::TextWrapped("%s", _licenseKey.UTF8String ?: "-");
                        ImGui::TextDisabled("Thời hạn");
                        ImGui::SameLine(108.0f);
                        ImGui::TextColored(ImVec4(0.22f, 0.74f, 0.97f, 1.0f), "%d giờ %d phút", hrs, mins);
                        ImGui::TextDisabled("Device ID");
                        ImGui::SameLine(108.0f);
                        ImGui::TextWrapped("%s", _deviceID.UTF8String ?: "-");
                        ImGui::EndChild();

                        ImGui::Spacing();
                        ImGui::BeginChild("##CardActions", ImVec2(0.0f, 0.0f), cardFlags);
                        float actW = ImGui::GetContentRegionAvail().x;
                        bool hasGetKey = (_getKeyURL.length > 0);
                        bool copiedActive = (now < _copiedFeedbackUntil);
                        bool sideBySide = (hasGetKey && actW >= 250.0f);
                        float leftW = sideBySide ? (actW - 8.0f) * 0.44f : actW;
                        float rightW = sideBySide ? (actW - 8.0f) - leftW : actW;

                        if (copiedActive) ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.08f, 0.52f, 0.38f, 0.95f));
                        if (ImGui::Button(copiedActive ? "Đã copy ID!" : "Copy Device ID", ImVec2(leftW, 32.0f))) {
                            [UIPasteboard generalPasteboard].string = _deviceID ?: @"";
                            _copiedFeedbackUntil = now + 2.0;
                        }
                        if (copiedActive) ImGui::PopStyleColor();
                        if (hasGetKey) {
                            if (sideBySide) ImGui::SameLine();
                            ImGui::PushStyleColor(ImGuiCol_Button, ImVec4(0.14f, 0.55f, 0.78f, 0.92f));
                            if (ImGui::Button("Mở trang Get Key (24h)", ImVec2(rightW, 32.0f))) {
                                NSURL *u = [NSURL URLWithString:_getKeyURL];
                                if (u) [[UIApplication sharedApplication] openURL:u options:@{} completionHandler:nil];
                            }
                            ImGui::PopStyleColor();
                        }
                        ImGui::EndChild();
                    } else if (_selectedTab == 1) {
                        ImGui::BeginChild("##CardVisual", ImVec2(0.0f, 0.0f), ImGuiChildFlags_Borders | ImGuiChildFlags_AutoResizeY);
                        ImGui::TextDisabled("Độ trong suốt nền kính");
                        ImGui::SetNextItemWidth(-1.0f);
                        if (ImGui::SliderFloat("##AlphaSlider", &_panelAlpha, 0.45f, 1.0f, "%.2f")) {
                            [[NSUserDefaults standardUserDefaults] setFloat:_panelAlpha forKey:kPrefAlpha];
                        }
                        ImGui::Spacing();
                        bool sp = _streamProofEnabled;
                        if (KTDrawToggleSwitch("sp", "Ẩn khi quay / chụp màn hình", "Bọc SecureTextEntry (StreamProof iOS)", &sp)) {
                            _streamProofEnabled = sp;
                            [[NSUserDefaults standardUserDefaults] setBool:sp forKey:kPrefStreamProof];
                            if (self.onStreamProofToggled) self.onStreamProofToggled(sp);
                        }
                        ImGui::Spacing();
                        bool pills = _showQuickPills;
                        if (KTDrawToggleSwitch("pills", "Thanh Quick Action Pills", "Nút bật/tắt nhanh ngoài màn hình trận", &pills)) {
                            self.showQuickPills = pills;
                            [[NSUserDefaults standardUserDefaults] setBool:pills forKey:kPrefShowPills];
                        }
                        ImGui::EndChild();
                    } else if (_selectedTab == 2) {
                        ImGuiChildFlags cardFlags = ImGuiChildFlags_Borders | ImGuiChildFlags_AutoResizeY;
                        ImGui::BeginChild("##CardSkin", ImVec2(0.0f, 0.0f), cardFlags);
                        ImGui::TextColored(ImVec4(0.55f, 0.85f, 1.00f, 1.0f), "Mod Skin & Catalog");
                        ImGui::Spacing();
                        ImGui::TextWrapped("Catalog sạch (KH4NHTU0N9/aov/main/data.json)");
                        Class tdCls = NSClassFromString(@"TDMenuController");
                        SEL sharedSel = NSSelectorFromString(@"shared");
                        SEL refreshSel = NSSelectorFromString(@"refreshRemoteCatalog");
                        id sharedMenu = nil;
                        if (tdCls && [tdCls respondsToSelector:sharedSel]) {
                            id (*sharedFn)(id, SEL) = (id (*)(id, SEL))[tdCls methodForSelector:sharedSel];
                            if (sharedFn) sharedMenu = sharedFn(tdCls, sharedSel);
                        }
                        bool canRefreshCatalog = (sharedMenu != nil && [sharedMenu respondsToSelector:refreshSel]);
                        ImGui::BeginDisabled(!canRefreshCatalog);
                        if (ImGui::Button("Làm mới Catalog", ImVec2(-1.0f, 30.0f)) && canRefreshCatalog) {
                            void (*refreshFn)(id, SEL) = (void (*)(id, SEL))[sharedMenu methodForSelector:refreshSel];
                            if (refreshFn) refreshFn(sharedMenu, refreshSel);
                        }
                        ImGui::EndDisabled();
                        if (!canRefreshCatalog) {
                            ImGui::TextDisabled("Khả dụng khi menu KTAOV đã tải.");
                        }
                        ImGui::EndChild();

                        ImGui::Spacing();
                        ImGui::BeginChild("##CardPills", ImVec2(0.0f, 0.0f), cardFlags);
                        bool showAim = _showPillAim;
                        if (KTDrawToggleSwitch("qAim", "Quick Pill: Aim", "Hiển thị công tắc nhanh Aim", &showAim)) {
                            _showPillAim = showAim;
                            [[NSUserDefaults standardUserDefaults] setBool:showAim forKey:kPrefShowPillAim];
                        }
                        bool showSell = _showPillSell;
                        if (KTDrawToggleSwitch("qSell", "Quick Pill: Auto Bán Đồ", "Hiển thị công tắc nhanh Bán Đồ", &showSell)) {
                            _showPillSell = showSell;
                            [[NSUserDefaults standardUserDefaults] setBool:showSell forKey:kPrefShowPillSell];
                        }
                        ImGui::EndChild();

                        ImGui::Spacing();
                        ImGui::BeginChild("##CardAutoEquip", ImVec2(0.0f, 0.0f), cardFlags);
                        {
                            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
                            bool fullSlotOnly = ([ud objectForKey:@"fullslot"] == nil) ? true : [ud boolForKey:@"fullslot"];
                            ImGui::TextColored(ImVec4(0.55f, 0.85f, 1.00f, 1.0f), "Auto Đổi Đồ");
                            ImGui::SameLine();
                            KTDrawBadge(fullSlotOnly ? "CHỈ FULL 6 Ô" : "MỌI LÚC",
                                        fullSlotOnly ? ImVec4(0.08f, 0.35f, 0.52f, 0.9f) : ImVec4(0.22f, 0.24f, 0.38f, 0.9f),
                                        fullSlotOnly ? ImVec4(0.38f, 0.88f, 1.0f, 1.0f) : ImVec4(0.75f, 0.80f, 0.90f, 1.0f));
                            if (ImGui::Checkbox("Chỉ đổi khi full đồ (6 ô)", &fullSlotOnly)) {
                                [ud setBool:fullSlotOnly forKey:@"fullslot"];
                                [ud synchronize];
                                [[NSNotificationCenter defaultCenter] postNotificationName:@"KTAOVFullSlotDidChange"
                                                                                    object:nil
                                                                                  userInfo:@{@"enabled": @(fullSlotOnly)}];
                            }

                            static const char *kEquipNames[8] = {
                                "Giáp Hồi Sinh",
                                "Cầu Băng Sương",
                                "Liềm Đoạt Mệnh",
                                "Thương Khung Kiếm",
                                "Thuẫn Nham Thạch",
                                "Hercules Thịnh Nộ",
                                "Cung Tà Ma",
                                "Xạ Nhật Cung"
                            };
                            NSArray<NSNumber *> *indices = [ud arrayForKey:@"selectedItemIndices"];
                            NSArray<NSNumber *> *states = [ud arrayForKey:@"itemEnabledStates"];
                            if (indices.count == 8 && states.count == 8) {
                                ImGui::Spacing();
                                ImGui::TextDisabled("Kéo thả hoặc ▲/▼ để đổi thứ tự:");
                                for (int i = 0; i < 8; ++i) {
                                    int itemID = indices[i].intValue;
                                    bool enabled = states[i].boolValue;
                                    const char *itemName = (itemID >= 0 && itemID < 8) ? kEquipNames[itemID] : "Trang bị";
                                    ImGui::PushID(i);
                                    bool rowEnabled = enabled;
                                    char chkId[32];
                                    snprintf(chkId, sizeof(chkId), "##eq%d", i);
                                    if (ImGui::Checkbox(chkId, &rowEnabled)) {
                                        [[NSNotificationCenter defaultCenter] postNotificationName:@"KTAOVToggleEquipRequest"
                                                                                            object:nil
                                                                                          userInfo:@{@"index": @(i)}];
                                    }
                                    ImGui::SameLine();
                                    float rowStartX = ImGui::GetCursorPosX();
                                    float btnPairW = 54.0f;
                                    float rowW = fmaxf(110.0f, ImGui::GetContentRegionAvail().x - btnPairW);
                                    ImGui::Selectable("##drag", false, ImGuiSelectableFlags_AllowOverlap, ImVec2(rowW, 22.0f));
                                    if (ImGui::BeginDragDropSource(ImGuiDragDropFlags_SourceAllowNullID)) {
                                        ImGui::SetDragDropPayload("KTAOV_EQUIP_SLOT", &i, sizeof(int));
                                        ImGui::Text("#%d  %s", i + 1, itemName);
                                        ImGui::EndDragDropSource();
                                    }
                                    if (ImGui::BeginDragDropTarget()) {
                                        if (const ImGuiPayload *payload = ImGui::AcceptDragDropPayload("KTAOV_EQUIP_SLOT")) {
                                            int fromIdx = *(const int *)payload->Data;
                                            if (fromIdx >= 0 && fromIdx < 8 && fromIdx != i) {
                                                [[NSNotificationCenter defaultCenter] postNotificationName:@"KTAOVMoveEquipRequest"
                                                                                                    object:nil
                                                                                                  userInfo:@{@"from": @(fromIdx), @"to": @(i)}];
                                            }
                                        }
                                        ImGui::EndDragDropTarget();
                                    }
                                    ImGui::SameLine(rowStartX + 4.0f);
                                    if (enabled) {
                                        ImGui::TextColored(ImVec4(0.22f, 0.74f, 0.97f, 1.0f), "#%d", i + 1);
                                        ImGui::SameLine(rowStartX + 34.0f);
                                        ImGui::TextUnformatted(itemName);
                                    } else {
                                        ImGui::TextDisabled("#%d", i + 1);
                                        ImGui::SameLine(rowStartX + 34.0f);
                                        ImGui::TextDisabled("%s", itemName);
                                    }
                                    ImGui::SameLine(rowStartX + rowW + 4.0f);
                                    ImGui::BeginDisabled(i == 0);
                                    if (ImGui::SmallButton("^") && i > 0) {
                                        [[NSNotificationCenter defaultCenter] postNotificationName:@"KTAOVMoveEquipRequest"
                                                                                            object:nil
                                                                                          userInfo:@{@"from": @(i), @"to": @(i - 1)}];
                                    }
                                    ImGui::EndDisabled();
                                    ImGui::SameLine();
                                    ImGui::BeginDisabled(i == 7);
                                    if (ImGui::SmallButton("v") && i < 7) {
                                        [[NSNotificationCenter defaultCenter] postNotificationName:@"KTAOVMoveEquipRequest"
                                                                                            object:nil
                                                                                          userInfo:@{@"from": @(i), @"to": @(i + 1)}];
                                    }
                                    ImGui::EndDisabled();
                                    ImGui::PopID();
                                }
                            } else {
                                ImGui::TextDisabled("Mở tab AUTO để đồng bộ lưới 8 món đồ.");
                            }
                        }
                        ImGui::EndChild();
                    } else if (_selectedTab == 3) {
                        ImGui::TextDisabled("ASLR Unity: 0x%llX", (unsigned long long)ktbridge::GetUnityASLRSlide());
                        if (ImGui::BeginTable("##antiban_tbl", 4, ImGuiTableFlags_Borders | ImGuiTableFlags_RowBg | ImGuiTableFlags_ScrollY, ImVec2(0.0f, -1.0f))) {
                            ImGui::TableSetupColumn("#", ImGuiTableColumnFlags_WidthFixed, 34.0f);
                            ImGui::TableSetupColumn("Vector", ImGuiTableColumnFlags_WidthStretch);
                            ImGui::TableSetupColumn("VA", ImGuiTableColumnFlags_WidthFixed, 86.0f);
                            ImGui::TableSetupColumn("Trạng thái", ImGuiTableColumnFlags_WidthFixed, 80.0f);
                            ImGui::TableHeadersRow();

                            size_t count = 0;
                            const ktbridge::AntibanVector *vecs = ktbridge::GetAntibanVectors(&count);
                            for (size_t i = 0; i < count; ++i) {
                                ImGui::TableNextRow();
                                ImGui::TableSetColumnIndex(0);
                                ImGui::Text("[%d]", vecs[i].index);
                                ImGui::TableSetColumnIndex(1);
                                ImGui::TextUnformatted(vecs[i].label);
                                ImGui::TableSetColumnIndex(2);
                                if (vecs[i].targetVA != 0) {
                                    ImGui::Text("0x%llX", (unsigned long long)vecs[i].targetVA);
                                } else {
                                    ImGui::TextDisabled("NULL");
                                }
                                ImGui::TableSetColumnIndex(3);
                                switch (vecs[i].state) {
                                    case ktbridge::AntibanState::Suppressed:
                                        ImGui::TextColored(ImVec4(0.25f, 0.94f, 0.55f, 1.0f), "Đã triệt tiêu");
                                        break;
                                    case ktbridge::AntibanState::Hooked:
                                        ImGui::TextColored(ImVec4(0.22f, 0.74f, 0.97f, 1.0f), "Đã Hook");
                                        break;
                                    case ktbridge::AntibanState::Monitored:
                                        ImGui::TextColored(ImVec4(0.98f, 0.78f, 0.24f, 1.0f), "Theo dõi");
                                        break;
                                    default:
                                        ImGui::TextColored(ImVec4(0.65f, 0.70f, 0.80f, 1.0f), "Chờ Unity");
                                        break;
                                }
                            }
                            ImGui::EndTable();
                        }
                    } else {
                        ImGui::BeginChild("##CardBridge", ImVec2(0.0f, 0.0f), ImGuiChildFlags_Borders | ImGuiChildFlags_AutoResizeY);
                        KTDrawBadge(ktbridge::IsUnityFrameworkLoaded() ? "UNITY LOADED" : "WAITING UNITY",
                                    ktbridge::IsUnityFrameworkLoaded() ? ImVec4(0.08f, 0.35f, 0.30f, 0.9f) : ImVec4(0.35f, 0.25f, 0.10f, 0.9f),
                                    ktbridge::IsUnityFrameworkLoaded() ? ImVec4(0.35f, 0.95f, 0.72f, 1.0f) : ImVec4(0.98f, 0.80f, 0.35f, 1.0f));
                        ImGui::Spacing();
                        ImGui::TextDisabled("Base Addr");
                        ImGui::SameLine(105.0f);
                        ImGui::Text("0x%lx", (unsigned long)ktbridge::GetUnityBaseAddress());
                        ImGui::TextDisabled("ASLR Slide");
                        ImGui::SameLine(105.0f);
                        ImGui::Text("0x%lx", (unsigned long)ktbridge::GetUnityASLRSlide());
                        ImGui::Spacing();
                        ImGui::TextWrapped("Gợi ý: Mùa game mới chỉ cần cập nhật offset/AOB scan trong KTGameBridge.mm và build lại bằng GitHub Actions.");
                        ImGui::EndChild();
                    }
                }
                ImGui::EndChild();
                ImGui::PopStyleColor();
            }
            ImGui::EndGroup();
        }
        ImGui::End();

        if (!openFlag) {
            self.menuOpen = NO;
            if (self.onMenuClosed) self.onMenuClosed();
        }
    }

    if (_showQuickPills && (_showPillAim || _showPillSell)) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        float px = _hasSavedPillsPos ? _lastSavedPillsX : (float)(safe.left + 16.0);
        float py = _hasSavedPillsPos ? _lastSavedPillsY : (float)(bounds.height - safe.bottom - 72.0);
        ImGui::SetNextWindowPos(ImVec2(px, py), ImGuiCond_FirstUseEver);
        ImGui::SetNextWindowBgAlpha(0.88f);
        ImGuiWindowFlags flags = ImGuiWindowFlags_AlwaysAutoResize | ImGuiWindowFlags_NoTitleBar;
        if (ImGui::Begin("##KTQuickPills", nullptr, flags)) {
            ImVec2 pPos = ImGui::GetWindowPos();
            ImVec2 pSize = ImGui::GetWindowSize();
            _activePillsRect = CGRectMake(pPos.x, pPos.y, pSize.x, pSize.y);
            if (!_hasSavedPillsPos ||
                fabsf(pPos.x - _lastSavedPillsX) >= 0.5f ||
                fabsf(pPos.y - _lastSavedPillsY) >= 0.5f) {
                _lastSavedPillsX = pPos.x;
                _lastSavedPillsY = pPos.y;
                _hasSavedPillsPos = YES;
                [ud setFloat:pPos.x forKey:kPrefPillsX];
                [ud setFloat:pPos.y forKey:kPrefPillsY];
            }

            BOOL hasStyler = (NSClassFromString(@"TDMenuController") != nil || NSClassFromString(@"KeyAuthGate") != nil);
            if (_showPillAim) {
                bool aimOn = [ud boolForKey:@"AimSkill"];
                ImGui::PushStyleColor(ImGuiCol_Button, aimOn ? ImVec4(0.14f, 0.62f, 0.88f, 0.95f) : ImVec4(0.14f, 0.17f, 0.30f, 0.90f));
                if (ImGui::Button(aimOn ? "Aim: ON" : "Aim: OFF")) {
                    if (hasStyler) {
                        [[NSNotificationCenter defaultCenter] postNotificationName:@"KTAOVToggleAimRequest" object:nil];
                    } else {
                        BOOL nextAim = !aimOn;
                        [ud setBool:nextAim forKey:@"AimSkill"];
                        [ud synchronize];
                        [[NSNotificationCenter defaultCenter] postNotificationName:@"TDFeatureStateDidChange" object:nil];
                    }
                }
                ImGui::PopStyleColor();
            }
            if (_showPillSell) {
                if (_showPillAim) ImGui::SameLine();
                bool sellOn = ([ud objectForKey:@"doiitem"] != nil)
                    ? [ud boolForKey:@"doiitem"]
                    : [ud boolForKey:@"TDAutoEquipment"];
                ImGui::PushStyleColor(ImGuiCol_Button, sellOn ? ImVec4(0.14f, 0.62f, 0.88f, 0.95f) : ImVec4(0.14f, 0.17f, 0.30f, 0.90f));
                if (ImGui::Button(sellOn ? "Bán Đồ: ON" : "Bán Đồ: OFF")) {
                    if (hasStyler) {
                        [[NSNotificationCenter defaultCenter] postNotificationName:@"KTAOVToggleAutoSellRequest" object:nil];
                    } else {
                        BOOL nextSell = !sellOn;
                        [ud setBool:nextSell forKey:@"TDAutoEquipment"];
                        [ud setBool:nextSell forKey:@"doiitem"];
                        [ud setBool:nextSell forKey:@"muaitem"];
                        [ud setDouble:(nextSell ? 1.0 : 0.0) forKey:@"checktime"];
                        [ud synchronize];
                        [[NSNotificationCenter defaultCenter] postNotificationName:@"TDFeatureStateDidChange" object:nil];
                    }
                }
                ImGui::PopStyleColor();
            }
        }
        ImGui::End();
    } else {
        _activePillsRect = CGRectZero;
    }

    ImGui::Render();
    ImGui_ImplMetal_RenderDrawData(ImGui::GetDrawData(), cmdBuf, enc);
    [enc endEncoding];
    [cmdBuf presentDrawable:drawable];
    [cmdBuf commit];
}
@end

static KTOverlayWindow *sOverlayWindow = nil;
static KTHideCaptureWrapper *sCaptureWrapper = nil;
static KTImGuiCanvasView *sCanvas = nil;
static UIButton *sFloatingBtn = nil;
static id sBgObserver = nil;
static id sFgObserver = nil;

@interface KTImGuiDragHelper : NSObject
+ (void)onTapFloating:(UIButton *)sender;
+ (void)onPanFloating:(UIPanGestureRecognizer *)pan;
@end

@implementation KTImGuiDragHelper
+ (void)onTapFloating:(UIButton *)sender {
    if (!sCanvas) return;
    sCanvas.menuOpen = !sCanvas.menuOpen;
}

+ (void)onPanFloating:(UIPanGestureRecognizer *)pan {
    if (!sOverlayWindow || !sFloatingBtn) return;
    CGPoint delta = [pan translationInView:sOverlayWindow];
    [pan setTranslation:CGPointZero inView:sOverlayWindow];
    CGRect bounds = sOverlayWindow.bounds;
    UIEdgeInsets safe = UIEdgeInsetsZero;
    if (@available(iOS 11.0, *)) {
        safe = sOverlayWindow.safeAreaInsets;
    }
    CGFloat halfW = sFloatingBtn.bounds.size.width * 0.5;
    CGFloat halfH = sFloatingBtn.bounds.size.height * 0.5;
    CGFloat nx = fmax(safe.left + halfW + 4, fmin(bounds.size.width - safe.right - halfW - 4, sFloatingBtn.center.x + delta.x));
    CGFloat ny = fmax(safe.top + halfH + 4, fmin(bounds.size.height - safe.bottom - halfH - 4, sFloatingBtn.center.y + delta.y));
    sFloatingBtn.center = CGPointMake(nx, ny);
    if (pan.state == UIGestureRecognizerStateEnded) {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud setFloat:(float)nx forKey:kPrefPosX];
        [ud setFloat:(float)ny forKey:kPrefPosY];
    }
}
@end

@implementation KTImGuiOverlay

+ (void)showInWindow:(UIWindow *)hostWindow
           serverURL:(NSString *)serverURL
          licenseKey:(NSString *)licenseKey
            deviceID:(NSString *)deviceID
           expiresAt:(double)expiresAt
           getKeyURL:(NSString *)getKeyURL {
    ktbridge::InstallDyldMonitor();

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!hostWindow) return;

        if (!sOverlayWindow) {
            if (@available(iOS 13.0, *)) {
                if (hostWindow.windowScene) {
                    sOverlayWindow = [[KTOverlayWindow alloc] initWithWindowScene:hostWindow.windowScene];
                }
            }
            if (!sOverlayWindow) {
                sOverlayWindow = [[KTOverlayWindow alloc] initWithFrame:hostWindow.bounds];
            }
            sOverlayWindow.backgroundColor = [UIColor clearColor];
            sOverlayWindow.windowLevel = UIWindowLevelAlert + 10;
            sOverlayWindow.rootViewController = [UIViewController new];
            sOverlayWindow.rootViewController.view.backgroundColor = [UIColor clearColor];

            sCaptureWrapper = [[KTHideCaptureWrapper alloc] initWithFrame:sOverlayWindow.bounds];
            [sOverlayWindow.rootViewController.view addSubview:sCaptureWrapper];

            sCanvas = [[KTImGuiCanvasView alloc] initWithFrame:sCaptureWrapper.bounds];
            [sCaptureWrapper.protectedContainer addSubview:sCanvas];
            [sCaptureWrapper setCaptureHidden:sCanvas.streamProofEnabled];

            sCanvas.onStreamProofToggled = ^(BOOL enabled) {
                [sCaptureWrapper setCaptureHidden:enabled];
                if (sFloatingBtn) [sCaptureWrapper.protectedContainer bringSubviewToFront:sFloatingBtn];
            };

            sFloatingBtn = [UIButton buttonWithType:UIButtonTypeCustom];
            sFloatingBtn.frame = CGRectMake(24, 140, 48, 48);
            sFloatingBtn.layer.cornerRadius = 24;
            sFloatingBtn.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.16 alpha:0.94];
            sFloatingBtn.layer.borderWidth = 1.6;
            sFloatingBtn.layer.borderColor = [UIColor colorWithRed:0.22 green:0.74 blue:0.97 alpha:0.95].CGColor;
            sFloatingBtn.layer.shadowColor = [UIColor colorWithRed:0.22 green:0.74 blue:0.97 alpha:1.0].CGColor;
            sFloatingBtn.layer.shadowRadius = 8.0;
            sFloatingBtn.layer.shadowOpacity = 0.55;
            sFloatingBtn.layer.shadowOffset = CGSizeZero;
            [sFloatingBtn setTitle:@"KT" forState:UIControlStateNormal];
            sFloatingBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
            [sFloatingBtn setTitleColor:[UIColor colorWithRed:0.88 green:0.96 blue:1.0 alpha:1.0] forState:UIControlStateNormal];

            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            if ([ud objectForKey:kPrefPosX] && [ud objectForKey:kPrefPosY]) {
                sFloatingBtn.center = CGPointMake([ud floatForKey:kPrefPosX], [ud floatForKey:kPrefPosY]);
            }
            [sFloatingBtn addTarget:[KTImGuiDragHelper class] action:@selector(onTapFloating:) forControlEvents:UIControlEventTouchUpInside];
            UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:[KTImGuiDragHelper class] action:@selector(onPanFloating:)];
            [sFloatingBtn addGestureRecognizer:pan];
            [sCaptureWrapper.protectedContainer addSubview:sFloatingBtn];

            sOverlayWindow.canvasView = sCanvas;
            sOverlayWindow.floatingButton = sFloatingBtn;

            if (!sBgObserver) {
                sBgObserver = [[NSNotificationCenter defaultCenter]
                    addObserverForName:UIApplicationDidEnterBackgroundNotification
                                object:nil
                                 queue:[NSOperationQueue mainQueue]
                            usingBlock:^(__unused NSNotification *note) {
                                [sCanvas setEnteredBackground:YES];
                            }];
            }
            if (!sFgObserver) {
                sFgObserver = [[NSNotificationCenter defaultCenter]
                    addObserverForName:UIApplicationDidBecomeActiveNotification
                                object:nil
                                 queue:[NSOperationQueue mainQueue]
                            usingBlock:^(__unused NSNotification *note) {
                                [sCanvas setEnteredBackground:NO];
                            }];
            }
        } else if (@available(iOS 13.0, *)) {
            if (hostWindow.windowScene && sOverlayWindow.windowScene != hostWindow.windowScene) {
                sOverlayWindow.windowScene = hostWindow.windowScene;
            }
        }

        sCanvas.serverURL = serverURL ?: @"";
        sCanvas.licenseKey = licenseKey ?: @"";
        sCanvas.deviceID = deviceID ?: @"";
        sCanvas.expiresAt = expiresAt;
        sCanvas.getKeyURL = getKeyURL;
        sOverlayWindow.hidden = NO;
    });
}

+ (void)hide {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sCanvas) {
            sCanvas.menuOpen = NO;
            sCanvas.showQuickPills = NO;
        }
        if (sOverlayWindow) {
            sOverlayWindow.hidden = YES;
        }
    });
}

+ (BOOL)isVisible {
    return sOverlayWindow != nil && !sOverlayWindow.hidden;
}

@end

#else

@implementation KTImGuiOverlay

#if __has_include(<UIKit/UIKit.h>)
+ (void)showInWindow:(UIWindow *)hostWindow
           serverURL:(NSString *)serverURL
          licenseKey:(NSString *)licenseKey
            deviceID:(NSString *)deviceID
           expiresAt:(double)expiresAt
           getKeyURL:(NSString *)getKeyURL {
    ktbridge::InstallDyldMonitor();
}
#endif

+ (void)hide {}
+ (BOOL)isVisible { return NO; }

@end

#endif
