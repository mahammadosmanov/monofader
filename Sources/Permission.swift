import Foundation

/// Reads the system audio recording permission. TCCAccessPreflight is private API
/// (see THIRD_PARTY_NOTICES.md); when it is missing the answer is "unknown".
enum AudioPermission {
    enum Status { case authorized, denied, unknown }

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private static let preflight: Preflight? = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
        .flatMap { dlsym($0, "TCCAccessPreflight") }
        .map { unsafeBitCast($0, to: Preflight.self) }

    static var status: Status {
        switch preflight?("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: .authorized
        case 1: .denied
        default: .unknown
        }
    }
}
