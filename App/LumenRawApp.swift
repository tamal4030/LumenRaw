import SwiftUI

@main
struct LumenRawApp: App {
    init() {
        DispatchQueue.global(qos: .userInitiated).async {
            CrashHandler.install()
            _ = try? PipelineCache.shared()
        }
        precondition(MemoryLayout<FrameTelemetryRecord>.stride == 136 &&
                     MemoryLayout<LrawGyroSample>.stride == 96 &&
                     MemoryLayout<LrawCheckpointHeader>.stride == 128 &&
                     MemoryLayout<LRLinearizeParams>.stride == 80 &&
                     MemoryLayout<LRLightTrailParams>.stride == 80 &&
                     MemoryLayout<LRMotionSmoothParams>.stride == 64 &&
                     MemoryLayout<LRP2State>.stride == 32 &&
                     MemoryLayout<LRSparseDarkEntry>.stride == 8 &&
                     MemoryLayout<LRBulbParams>.stride == 96)
        DispatchQueue.global(qos: .utility).async {
            let system = SystemSnapshot.read()
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
            LogStore.shared.notice("LumenRaw \(version) (\(build)) startup | \(system.modelIdentifier) iOS \(system.iOSVersion)")
        }
    }

    var body: some Scene {
        WindowGroup {
            CameraView(usbMode: USBMode.launch(ProcessInfo.processInfo.arguments))
                .preferredColorScheme(.dark)
        }
    }
}
