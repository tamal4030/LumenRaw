import SwiftUI

@main
struct LumenRawApp: App {
    init() {
        CrashHandler.install()
        let system = SystemSnapshot.read()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        LogStore.shared.notice("LumenRaw \(version) (\(build)) startup | \(system.modelIdentifier) iOS \(system.iOSVersion)")
    }

    var body: some Scene {
        WindowGroup {
            CameraView()
                .preferredColorScheme(.dark)
        }
    }
}
