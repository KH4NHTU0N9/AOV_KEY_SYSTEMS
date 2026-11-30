// ios-sdk/Sources/KeyAuthSDK/KTTelemetryShield.swift
#if canImport(UIKit)
import Foundation
import ObjectiveC

/// Runtime shield neutralizing CrashSight memory/signal/screenshot/upload monitors
/// and anogs window screenshot capture while keeping required ACE heartbeats intact.
enum KTTelemetryShield {
    private static var installed = false

    static func installIfNeeded() {
        guard !installed else { return }
        installed = true

        // 1. Neutralize CrashSight class entrypoints & upload/signal/memory monitors
        if let csClass: AnyClass = objc_getClass("CrashSight") as? AnyClass,
           let meta: AnyClass = object_getClass(csClass) {
            swizzleVoidOneObj(cls: meta, name: "startWithAppId:")
            swizzleVoidOneObj(cls: meta, name: "startWithConfig:")
            swizzleVoidTwoObj(cls: meta, name: "startWithAppId:config:")
            swizzleVoidStartAppDevConfig(cls: meta, name: "startWithAppId:developmentDevice:config:")
            swizzleVoidOneObj(cls: meta, name: "reportException:")
            swizzleVoidOneObj(cls: meta, name: "reportError:")
            swizzleVoidTwoObj(cls: meta, name: "reportLogInfo:message:")
            swizzleVoidNoArg(cls: meta, name: "closeCrashReport")
        }

        if let mgrClass: AnyClass = objc_getClass("CSCrashSightManager") as? AnyClass {
            swizzleVoidNoArg(cls: mgrClass, name: "start")
            swizzleBoolOneObj(cls: mgrClass, name: "shouldEnableModule:", value: false)
            swizzleBoolOneObj(cls: mgrClass, name: "shouldEnableSDK:", value: false)
            swizzleVoidThreeObj(cls: mgrClass, name: "reportException:reason:extraInfo:")
            swizzleVoidThreeObj(cls: mgrClass, name: "reportError:reason:extraInfo:")
        }

        if let memMonClass: AnyClass = objc_getClass("CSMemoryVirtualMonitorManager") as? AnyClass {
            swizzleVoidNoArg(cls: memMonClass, name: "start")
            swizzleBoolNoArg(cls: memMonClass, name: "shouldEnable", value: false)
        }

        if let shotMgrClass: AnyClass = objc_getClass("CSScreenshotManager") as? AnyClass {
            swizzleVoidNoArg(cls: shotMgrClass, name: "hookPresentMethod")
            swizzleObjNoArgNil(cls: shotMgrClass, name: "genJPEG")
        }

        if let sigClass: AnyClass = objc_getClass("CSCrashSignalHandler") as? AnyClass {
            swizzleBoolNoArg(cls: sigClass, name: "installHandler", value: true)
        }

        if let uploadClass: AnyClass = objc_getClass("CSUploadOperation") as? AnyClass {
            swizzleBoolNoArg(cls: uploadClass, name: "shouldUpload", value: false)
            swizzleBoolNoArg(cls: uploadClass, name: "shouldPersist", value: false)
            swizzleVoidNoArg(cls: uploadClass, name: "sendHttpRequest")
            swizzleVoidNoArg(cls: uploadClass, name: "sendTcpRequest")
            swizzleVoidNoArg(cls: uploadClass, name: "uploadAttchmentFileForError")
            swizzleVoidNoArg(cls: uploadClass, name: "tryUploadAttchmentFileForError")
            swizzleVoidNoArg(cls: uploadClass, name: "main")
        }

        // 2. Neutralize anogs ScreenShot capture without touching _AnoSDKGetReportData* heartbeats
        if let anoShotClass: AnyClass = objc_getClass("ScreenShot") as? AnyClass {
            swizzleVoidOneObj(cls: anoShotClass, name: "takeScreenShotEx:")
            swizzleObjOneObjNil(cls: anoShotClass, name: "screenshotOfView:")
            swizzlePtrOneObjNil(cls: anoShotClass, name: "getBufFromImage:")
        }
    }

    private static func swizzleVoidNoArg(cls: AnyClass, name: String) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject) -> Void = { _ in }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleVoidOneObj(cls: AnyClass, name: String) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject, AnyObject?) -> Void = { _, _ in }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleVoidTwoObj(cls: AnyClass, name: String) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Void = { _, _, _ in }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleVoidThreeObj(cls: AnyClass, name: String) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject, AnyObject?, AnyObject?, AnyObject?) -> Void = { _, _, _, _ in }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleVoidStartAppDevConfig(cls: AnyClass, name: String) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject, AnyObject?, Bool, AnyObject?) -> Void = { _, _, _, _ in }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleBoolNoArg(cls: AnyClass, name: String, value: Bool) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject) -> Bool = { _ in value }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleBoolOneObj(cls: AnyClass, name: String, value: Bool) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject, AnyObject?) -> Bool = { _, _ in value }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleObjNoArgNil(cls: AnyClass, name: String) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject) -> AnyObject? = { _ in nil }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzleObjOneObjNil(cls: AnyClass, name: String) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject, AnyObject?) -> AnyObject? = { _, _ in nil }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    private static func swizzlePtrOneObjNil(cls: AnyClass, name: String) {
        let sel = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        let block: @convention(block) (AnyObject, AnyObject?) -> UnsafeMutableRawPointer? = { _, _ in nil }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }
}
#endif
