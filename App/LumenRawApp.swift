import SwiftUI
import os

@main
struct LumenRawApp: App {
    init() {
        ProbeLog.logger.notice("LUMENRAW | PHASE 1 | CAMERA STARTUP")
    }

    var body: some Scene {
        WindowGroup {
            CameraView()
                .preferredColorScheme(.dark)
        }
    }
}
