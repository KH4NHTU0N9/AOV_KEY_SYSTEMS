// ios-sdk/Tests/KeyAuthSDKTests/KTCleanMirrorTests.swift
import Foundation
import KeyAuthBridge
@testable import KeyAuthSDK
import ObjectiveC
import XCTest
import zlib

final class KTCleanMirrorTests: XCTestCase {
    private func crc32Bytes(_ data: Data) -> UInt32 {
        return data.withUnsafeBytes { raw in
            UInt32(crc32(0, raw.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)))
        }
    }

    private func buildTestZip(entries: [(name: String, data: Data, deflate: Bool)]) throws -> Data {
        var out = Data()
        var central = Data()

        func appendU16(_ d: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            d.append(Data(bytes: &le, count: 2))
        }
        func appendU32(_ d: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            d.append(Data(bytes: &le, count: 4))
        }

        for entry in entries {
            let localOffset = UInt32(out.count)
            let nameData = Data(entry.name.utf8)
            let crc = crc32Bytes(entry.data)
            let payload: Data
            let method: UInt16

            if entry.deflate {
                var stream = z_stream()
                XCTAssertEqual(
                    deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)),
                    Z_OK
                )
                var comp = Data(count: max(64, entry.data.count + 64))
                let compCount = comp.count
                let status: Int32 = entry.data.withUnsafeBytes { inPtr in
                    comp.withUnsafeMutableBytes { outPtr in
                        stream.next_in = UnsafeMutablePointer(mutating: inPtr.bindMemory(to: Bytef.self).baseAddress)
                        stream.avail_in = uInt(entry.data.count)
                        stream.next_out = outPtr.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(compCount)
                        return deflate(&stream, Z_FINISH)
                    }
                }
                XCTAssertEqual(status, Z_STREAM_END)
                let totalOut = Int(stream.total_out)
                deflateEnd(&stream)
                payload = comp.prefix(totalOut)
                method = 8
            } else {
                payload = entry.data
                method = 0
            }

            appendU32(&out, 0x04034B50)
            appendU16(&out, 20)
            appendU16(&out, 0)
            appendU16(&out, method)
            appendU16(&out, 0)
            appendU16(&out, 0)
            appendU32(&out, crc)
            appendU32(&out, UInt32(payload.count))
            appendU32(&out, UInt32(entry.data.count))
            appendU16(&out, UInt16(nameData.count))
            appendU16(&out, 0)
            out.append(nameData)
            out.append(payload)

            appendU32(&central, 0x02014B50)
            appendU16(&central, 0x031E)
            appendU16(&central, 20)
            appendU16(&central, 0)
            appendU16(&central, method)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, crc)
            appendU32(&central, UInt32(payload.count))
            appendU32(&central, UInt32(entry.data.count))
            appendU16(&central, UInt16(nameData.count))
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, 0o100755 << 16)
            appendU32(&central, localOffset)
            central.append(nameData)
        }

        let cdOffset = UInt32(out.count)
        let cdSize = UInt32(central.count)
        out.append(central)

        appendU32(&out, 0x06054B50)
        appendU16(&out, 0)
        appendU16(&out, 0)
        appendU16(&out, UInt16(entries.count))
        appendU16(&out, UInt16(entries.count))
        appendU32(&out, cdSize)
        appendU32(&out, cdOffset)
        appendU16(&out, 0)
        return out
    }

    func testZipExtractAndMirrorPathResolution() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ktmirror-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let zipFile = tmp.appendingPathComponent("AoVCheat.zip")
        let mirrorDir = tmp.appendingPathComponent("Mirror")
        let storedContent = Data("stored-clean-anogs".utf8)
        let deflatedContent = Data(String(repeating: "clean-unity-framework-block-", count: 200).utf8)

        let zipData = try buildTestZip(entries: [
            ("kgvn.app/", Data(), false),
            ("kgvn.app/Info.plist", storedContent, false),
            ("kgvn.app/Frameworks/UnityFramework.framework/UnityFramework", deflatedContent, true),
            ("../escape.txt", Data("bad".utf8), false),
        ])
        try zipData.write(to: zipFile)

        XCTAssertTrue(KTCleanMirrorExtractZip(zipFile.path, mirrorDir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("escape.txt").path))

        let mirrorApp = mirrorDir.appendingPathComponent("kgvn.app").path
        let extractedInfo = try Data(contentsOf: URL(fileURLWithPath: mirrorApp + "/Info.plist"))
        let extractedUnity = try Data(contentsOf: URL(fileURLWithPath: mirrorApp + "/Frameworks/UnityFramework.framework/UnityFramework"))
        XCTAssertEqual(extractedInfo, storedContent)
        XCTAssertEqual(extractedUnity, deflatedContent)

        let liveBundle = "/private/var/containers/Bundle/Application/UUID-123/kgvn.app"
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX))

        // Match with /private and without /private
        XCTAssertTrue(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/Info.plist", &buf, buf.count))
        XCTAssertEqual(String(cString: buf), "\(mirrorApp)/Info.plist")

        let noPrivInput = "/var/containers/Bundle/Application/UUID-123/kgvn.app/Frameworks/UnityFramework.framework/UnityFramework"
        XCTAssertTrue(KTCleanMirrorResolvePath(liveBundle, mirrorApp, noPrivInput, &buf, buf.count))
        XCTAssertEqual(String(cString: buf), "\(mirrorApp)/Frameworks/UnityFramework.framework/UnityFramework")

        // Skip Data/ and injected frameworks/artifacts even if queried under live bundle
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/Data/sharedassets0.assets", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/Frameworks/KTAOV.framework/KTAOV", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/Frameworks/KeyAuthSDK.framework/KeyAuthSDK", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/Frameworks/Runtime9r53i.framework/Runtime9r53i", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/AoVCheat.zip", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/embedded.mobileprovision", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/SignedByEsign", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/icon.png", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/icon@2x.png", &buf, buf.count))
        XCTAssertFalse(KTCleanMirrorResolvePath(liveBundle, mirrorApp, "\(liveBundle)/icon@3x.png", &buf, buf.count))
    }

    func testCleanMirrorInstallInitializesFishhookIdempotently() {
        KTCleanMirrorInstall()
        KTCleanMirrorInstall()
        _ = KTCleanMirrorIsReady()
        // Normal stat and opendir outside bundle must still work cleanly through hooked calls
        var st = stat()
        XCTAssertEqual(stat("/tmp", &st), 0)
        if let dir = opendir("/tmp") {
            XCTAssertNotNil(readdir(dir))
            closedir(dir)
        } else {
            XCTFail("opendir(/tmp) failed after KTCleanMirrorInstall")
        }
    }

    func testLiveOnlyRelativeAllowsRealAovnetReads() {
        XCTAssertTrue(KTCleanMirrorIsLiveOnlyRelative("Frameworks/aovnet.framework"))
        XCTAssertTrue(KTCleanMirrorIsLiveOnlyRelative("Frameworks/aovnet.framework/aovnet"))
        XCTAssertFalse(KTCleanMirrorIsLiveOnlyRelative("Frameworks/aovnet.framework.bak/aovnet"))
        XCTAssertFalse(KTCleanMirrorIsLiveOnlyRelative("Frameworks/UnityFramework.framework/UnityFramework"))
        XCTAssertFalse(KTCleanMirrorIsLiveOnlyRelative("Frameworks/anogs.framework/anogs"))

        let liveBundle = "/private/var/containers/Bundle/Application/UUID-123/kgvn.app"
        let zipPath = "\(liveBundle)/AoVCheat.zip"
        let sdkPath = "\(liveBundle)/Frameworks/KeyAuthSDK.framework/KeyAuthSDK"

        // AoVCheat.zip must stay hidden from anogs/anort, but remain readable for aovnet itself.
        XCTAssertTrue(KTCleanMirrorShouldHidePathForRole(liveBundle, zipPath, true, false))
        XCTAssertFalse(KTCleanMirrorShouldHidePathForRole(liveBundle, zipPath, false, true))
        XCTAssertFalse(KTCleanMirrorShouldHidePathForRole(liveBundle, zipPath, false, false))

        // Injected auth framework remains hidden from both anti-tamper and aovnet callers.
        XCTAssertTrue(KTCleanMirrorShouldHidePathForRole(liveBundle, sdkPath, true, false))
        XCTAssertTrue(KTCleanMirrorShouldHidePathForRole(liveBundle, sdkPath, false, true))
        XCTAssertFalse(KTCleanMirrorShouldHidePathForRole(liveBundle, sdkPath, false, false))
    }

    func testYongBridgeDefersOpenUntilAuthorizedAndNeutralizesAntiCrack() throws {
        KeyAuthGate.setLicenseStateForTesting(authorized: false)
        defer { KeyAuthGate.setLicenseStateForTesting(authorized: false) }

        var origOpenCalled = false
        var origAntiCrackCalled = false

        // Register dynamic mock YONG38 class if not already registered
        let cls: AnyClass
        if let existing = NSClassFromString("YONG38") {
            cls = existing
        } else {
            guard let pair = objc_allocateClassPair(NSObject.self, "YONG38", 0) else {
                XCTFail("Failed to allocate mock YONG38 class")
                return
            }

            let origOpenImp = imp_implementationWithBlock({ (_: AnyObject, _: AnyObject?, _: AnyObject?) in
                origOpenCalled = true
            } as @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Void)
            let origAcImp = imp_implementationWithBlock({ (_: AnyObject) in
                origAntiCrackCalled = true
            } as @convention(block) (AnyObject) -> Void)
            let boolFalseImp = imp_implementationWithBlock({ (_: AnyObject) -> Bool in
                return false
            } as @convention(block) (AnyObject) -> Bool)
            let intZeroImp = imp_implementationWithBlock({ (_: AnyObject) -> Int in
                return 0
            } as @convention(block) (AnyObject) -> Int)
            let emptyStrImp = imp_implementationWithBlock({ (_: AnyObject) -> NSString in
                return ""
            } as @convention(block) (AnyObject) -> NSString)

            class_addMethod(pair, NSSelectorFromString("open:onErr:"), origOpenImp, "v@:@@")
            class_addMethod(pair, NSSelectorFromString("_antiCrackStart"), origAcImp, "v@:")
            class_addMethod(pair, NSSelectorFromString("isActivated"), boolFalseImp, "B@:")
            class_addMethod(pair, NSSelectorFromString("udidRegistered"), boolFalseImp, "B@:")
            class_addMethod(pair, NSSelectorFromString("daysLeft"), intZeroImp, "q@:")
            class_addMethod(pair, NSSelectorFromString("storedKey"), emptyStrImp, "@@:")
            class_addMethod(pair, NSSelectorFromString("deviceId"), emptyStrImp, "@@:")
            class_addMethod(pair, NSSelectorFromString("expirationDate"), emptyStrImp, "@@:")
            class_addMethod(pair, NSSelectorFromString("packageName"), emptyStrImp, "@@:")
            objc_registerClassPair(pair)
            cls = pair
        }

        XCTAssertTrue(KTYongBridgeInstallIfNeeded())
        guard let inst = (cls as? NSObject.Type)?.init() else {
            XCTFail("Failed to instantiate YONG38")
            return
        }

        inst.perform(NSSelectorFromString("_antiCrackStart"))

        let isActSel = NSSelectorFromString("isActivated")
        typealias BoolFn = @convention(c) (AnyObject, Selector) -> Bool
        let actFn = unsafeBitCast(class_getMethodImplementation(cls, isActSel)!, to: BoolFn.self)
        XCTAssertFalse(actFn(inst, isActSel))

        var menuOpened = false
        let completion: @convention(block) () -> Void = {
            menuOpened = true
        }
        let openSel = NSSelectorFromString("open:onErr:")
        typealias OpenFn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void
        let openFn = unsafeBitCast(class_getMethodImplementation(cls, openSel)!, to: OpenFn.self)
        openFn(inst, openSel, completion as AnyObject, nil)

        // Must stay locked until KeyAuthGate authorizes
        XCTAssertFalse(menuOpened)
        XCTAssertFalse(origOpenCalled)
        XCTAssertFalse(origAntiCrackCalled)

        let exp = Date().timeIntervalSince1970 + 86400 * 3
        KeyAuthGate.setLicenseStateForTesting(
            authorized: true,
            key: "KTAOV-TEST-YONG-1234",
            deviceID: "DEV-UUID-9999",
            expiresAt: exp
        )
        NotificationCenter.default.post(name: Notification.Name("KTKeyAuthDidAuthorizeNotification"), object: nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertTrue(menuOpened)
        XCTAssertFalse(origOpenCalled)
        XCTAssertFalse(origAntiCrackCalled)
        XCTAssertTrue(actFn(inst, isActSel))

        let keySel = NSSelectorFromString("storedKey")
        let keyVal = inst.perform(keySel)?.takeUnretainedValue() as? String
        XCTAssertEqual(keyVal, "KTAOV-TEST-YONG-1234")

        let devSel = NSSelectorFromString("deviceId")
        let devVal = inst.perform(devSel)?.takeUnretainedValue() as? String
        XCTAssertEqual(devVal, "DEV-UUID-9999")

        let daysSel = NSSelectorFromString("daysLeft")
        typealias IntFn = @convention(c) (AnyObject, Selector) -> Int
        let daysFn = unsafeBitCast(class_getMethodImplementation(cls, daysSel)!, to: IntFn.self)
        XCTAssertEqual(daysFn(inst, daysSel), 3)

        let expSel = NSSelectorFromString("expirationDate")
        let expVal = inst.perform(expSel)?.takeUnretainedValue() as? String
        XCTAssertFalse((expVal ?? "").isEmpty)
    }
}
