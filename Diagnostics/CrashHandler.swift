import Foundation

enum CrashHandler {
    static func install() {
        let store = LogStore.shared
        let status = store.pendingCrash.path.withCString { LRInstallCrashSignals($0) }
        guard status == 0 else {
            store.error("Crash recording unavailable (errno \(status))")
            return
        }
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.joined(separator: "\n")
            let report = "Uncaught \(exception.name.rawValue) | \(exception.reason ?? "No reason")\n\(stack)\n"
            report.withCString { LRWriteException($0, report.utf8.count) }
        }
    }
}
