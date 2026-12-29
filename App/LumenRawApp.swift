import SwiftUI

@main
struct LumenRawApp: App {
    init() {
        CrashHandler.install()
        let system = SystemSnapshot.read()
        LogStore.shared.notice("LumenRaw 1.1 startup | \(system.modelIdentifier) iOS \(system.iOSVersion)")
    }

    var body: some Scene {
        WindowGroup {
            CameraView()
                .preferredColorScheme(.dark)
        }
    }
}
