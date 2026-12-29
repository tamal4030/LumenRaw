import SwiftUI

struct LogConsoleView: View {
    private enum Filter: String, CaseIterable {
        case all = "All", issues = "Warnings & Errors", crashes = "Crashes"

        func includes(_ entry: LogEntry) -> Bool {
            switch self {
            case .all: true
            case .issues: entry.level == .warning || entry.level == .error
            case .crashes: entry.level == .crash
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var entries: [LogEntry] = []
    @State private var revision = -1
    @State private var filter = Filter.all
    @State private var confirming = false
    @State private var copied = false
    @State private var failure: String?
    private let store = LogStore.shared

    var body: some View {
        let visible = entries.filter(filter.includes)
        let report = visible.map(\.text).joined(separator: "\n")
        NavigationStack {
            VStack(spacing: 12) {
                Picker("Log level", selection: $filter) {
                    ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).padding(.horizontal)
                if let failure { Text(failure).font(.caption).foregroundStyle(.red) }
                if visible.isEmpty {
                    ContentUnavailableView("No matching logs", systemImage: "doc.text.magnifyingglass")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(visible.indices, id: \.self) { index in
                                let entry = visible[index]
                                Text(verbatim: entry.text)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(color(entry.level))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Divider()
                            }
                        }.padding(.horizontal)
                    }
                }
                HStack(spacing: 12) {
                    Button {
                        UIPasteboard.general.string = report
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy Logs", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    ShareLink(item: report) { Label("Share Logs", systemImage: "square.and.arrow.up") }
                }
                .font(.subheadline.weight(.semibold)).buttonStyle(.glass)
                .disabled(visible.isEmpty).padding(.bottom, 8)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Error & Crash Logs").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear", role: .destructive) { confirming = true }.disabled(entries.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .confirmationDialog("Delete all logs and crash reports?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Clear All", role: .destructive) {
                    Task {
                        do {
                            try await Task.detached(priority: .utility) { [store] in try store.clear() }.value
                            failure = nil
                            reload()
                        } catch { failure = error.localizedDescription }
                    }
                }
            }
            .onChange(of: filter) { copied = false }
            .task {
                store.acknowledge()
                while !Task.isCancelled {
                    reload()
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
        .tint(.cameraYellow).preferredColorScheme(.dark)
    }

    private func reload() {
        guard let next = store.snapshot(after: revision) else { return }
        revision = next.revision
        entries = next.entries
        copied = false
    }

    private func color(_ level: LogLevel) -> Color {
        switch level {
        case .notice: .white.opacity(0.86)
        case .warning: .yellow
        case .error: .orange
        case .crash: .red
        }
    }
}
