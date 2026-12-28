import SwiftUI
import os

@main
struct LumenRawApp: App {
    init() {
        ProbeLog.logger.notice("=== LUMENRAW | PHASE 0 | HARDWARE PROBE | STARTUP ===")
    }

    var body: some Scene {
        WindowGroup {
            ProbeView()
                .preferredColorScheme(.dark)
        }
    }
}
