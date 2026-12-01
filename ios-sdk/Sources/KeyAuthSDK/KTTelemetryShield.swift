// ios-sdk/Sources/KeyAuthSDK/KTTelemetryShield.swift
#if canImport(UIKit)
import Foundation

/// Preserves original CrashSight and anogs integrity checks without injecting foreign IMP hooks
/// into anti-cheat or crash SDK selectors (prevents black_module_macho / HBCheck flags).
enum KTTelemetryShield {
    private static var installed = false

    static func installIfNeeded() {
        guard !installed else { return }
        installed = true
        // Intentionally passive: keep CrashSight / anogs IMPs and telemetry heartbeats untouched.
    }
}
#endif
