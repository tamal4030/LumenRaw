import Darwin
import Foundation
import os

enum ProbeLog {
    static let logger = Logger(subsystem: "com.lumenraw.app", category: "HardwareProbe")
}

struct SystemSnapshot: Encodable, Sendable {
    let modelIdentifier: String
    let iOSVersion: String
    let osDescription: String
    let physicalMemoryBytes: UInt64
    let osProcAvailableMemoryBytes: Int
    let thermalState: String
    let lowPowerMode: Bool

    static func read() -> Self {
        var system = utsname()
        let success = uname(&system) == 0
        let model = withUnsafeBytes(of: &system.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        let process = ProcessInfo.processInfo
        let osVersion = process.operatingSystemVersion
        return Self(
            modelIdentifier: success ? model : "unknown",
            iOSVersion: "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)",
            osDescription: process.operatingSystemVersionString,
            physicalMemoryBytes: process.physicalMemory,
            osProcAvailableMemoryBytes: os_proc_available_memory(),
            thermalState: thermalStateName,
            lowPowerMode: process.isLowPowerModeEnabled
        )
    }

    static var thermalStateName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
    }
}
