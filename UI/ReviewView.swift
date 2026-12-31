import Photos
import SwiftUI

// Both the viewer and activity completion retain the same lease. The last
// owner removes the file, including after cancellation or sheet dismissal.
private final class ReviewOriginal: Sendable {
    let url: URL
    init(_ url: URL) { self.url = url }
    deinit {
        let file = url
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: file) }
    }
}

struct ReviewView: View {
    let album: PhotoAlbum
    let cameraReleased: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var decoder = ReviewDecoder()
    @State private var items: [AlbumItem] = []
    @State private var index = 0
    @State private var loaded = false
    @State private var detail: ReviewImage?
    @State private var original: ReviewOriginal?
    @State private var share = false
    @State private var info = false
    @State private var zoomed = false
    @State private var error: String?
    @State private var deleting = false
    private var selected: AlbumItem? { items.indices.contains(index) ? items[index] : nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let detail {
                ZoomImage(image: detail.image, zoomed: $zoomed)
                    .id(selected)
                    .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { gesture in
                        let t = gesture.translation
                        guard !zoomed, !deleting, abs(t.width) > 60, abs(t.width) > abs(t.height) else { return }
                        page(t.width < 0 ? 1 : -1)
                    })
            } else if loaded && items.isEmpty {
                ContentUnavailableView("No photos yet", systemImage: "photo.on.rectangle",
                                       description: Text("Pictures saved to the LumenRaw album appear here."))
            } else if error == nil {
                ProgressView().tint(.white)
            }
            VStack(spacing: 14) {
                HStack {
                    Button("Close", systemImage: "xmark") { dismiss() }
                    Spacer()
                    if !items.isEmpty { Text("\(index + 1) / \(items.count)").monospacedDigit().font(.subheadline) }
                    Spacer()
                    Button("Metadata", systemImage: info ? "info.circle.fill" : "info.circle") { info.toggle() }
                        .tint(info ? Color.cameraYellow : .white)
                }
                Spacer()
                if let error {
                    Text(error).font(.callout).padding().background(.black.opacity(0.7), in: .rect(cornerRadius: 16))
                }
                if info, let detail { metadata(detail) }
                if selected != nil {
                    HStack {
                        Button("Share original", systemImage: "square.and.arrow.up") { share = true }
                            .disabled(original == nil)
                        Spacer()
                        Button("Newer photo", systemImage: "chevron.left") { page(-1) }.disabled(index == 0)
                        Button("Older photo", systemImage: "chevron.right") { page(1) }.disabled(index + 1 >= items.count)
                        Spacer()
                        Button("Delete", systemImage: "trash", role: .destructive) { remove() }
                    }
                    .disabled(deleting)
                }
            }
            .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large)
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .foregroundStyle(.white).tint(.white)
        .task {
            if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            }
            items = await album.recent()
            loaded = true
            if !PhotoAlbum.authorized { error = "Allow Photos access in Settings to review this album." }
        }
        .task(id: selected) {
            clear()
            guard let item = selected else { return }
            do {
                let file = ReviewOriginal(try await album.original(item))
                try Task.checkCancellation()
                original = file
                let image = try await decoder.load(file.url,cameraReleased: cameraReleased)
                guard !Task.isCancelled else { return }
                detail = image
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .sheet(isPresented: $share) {
            if let original { ActivitySheet(file: original) }
        }
        .onDisappear { clear() }
        .onChange(of: error) { if let error { LogStore.shared.error("Review | \(error)") } }
    }

    private func page(_ delta: Int) {
        guard items.indices.contains(index + delta) else { return }
        clear()
        index += delta
    }

    private func clear() {
        original = nil
        detail = nil
        zoomed = false
        error = nil
    }

    private func remove() {
        guard let item = selected else { return }
        deleting = true
        Task {
            defer { deleting = false }
            do {
                try await album.delete(item)
                clear()
                items.removeAll { $0 == item }
                index = min(index, max(0, items.count - 1))
            } catch { self.error = error.localizedDescription }
        }
    }

    private func metadata(_ d: ReviewImage) -> some View {
        HStack(spacing: 14) {
            Histogram(bins: d.bins, mode: .rgb).frame(maxWidth: 140, minHeight: 76, maxHeight: 92)
            VStack(alignment: .leading, spacing: 5) {
                Text(d.lens).fontWeight(.semibold)
                Text("\(d.format)  ·  \(d.fileSize)")
                Text("\(d.resolution)  ·  \(d.ratio)")
                Text(d.exposure)
                Text("\(d.whiteBalance)  ·  \(d.gps ? "GPS" : "No GPS")")
            }.font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.72)
        }
        .padding(14)
        .background(.black.opacity(0.72), in: .rect(cornerRadius: 22))
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let file: ReviewOriginal
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let activity = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        activity.completionWithItemsHandler = { [file] _,_,_,_ in withExtendedLifetime(file) {} }
        return activity
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ZoomImage: UIViewRepresentable {
    let image: CGImage
    @Binding var zoomed: Bool

    final class Scroll: UIScrollView, UIScrollViewDelegate {
        let picture = UIImageView()
        var report: ((Bool) -> Void)?
        private var previous = CGSize.zero
        override func layoutSubviews() {
            super.layoutSubviews()
            guard previous != bounds.size, bounds.width > 0, bounds.height > 0,
                  let size = picture.image?.size else { return }
            previous = bounds.size
            minimumZoomScale = min(bounds.width / size.width, bounds.height / size.height)
            maximumZoomScale = max(4, minimumZoomScale * 6)
            zoomScale = minimumZoomScale
            centerPicture()
        }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            centerPicture()
            report?(zoomScale > minimumZoomScale * 1.01)
        }
        private func centerPicture() {
            let x = max(0, (bounds.width - contentSize.width) / 2)
            let y = max(0, (bounds.height - contentSize.height) / 2)
            contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        }
        @objc func toggle(_ tap: UITapGestureRecognizer) {
            if zoomScale > minimumZoomScale * 1.01 { setZoomScale(minimumZoomScale, animated: true); return }
            let scale = max(minimumZoomScale * 1.1, 1 / traitCollection.displayScale)
            let point = tap.location(in: picture)
            let w = bounds.width / scale, h = bounds.height / scale
            zoom(to: CGRect(x: point.x - w/2, y: point.y - h/2, width: w, height: h), animated: true)
        }
    }

    func makeUIView(context: Context) -> Scroll {
        let scroll = Scroll()
        scroll.delegate = scroll
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.picture.image = UIImage(cgImage: image)
        scroll.picture.sizeToFit()
        scroll.addSubview(scroll.picture)
        scroll.contentSize = scroll.picture.bounds.size
        scroll.report = { state in Task { @MainActor in zoomed = state } }
        let tap = UITapGestureRecognizer(target: scroll, action: #selector(Scroll.toggle(_:)))
        tap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(tap)
        return scroll
    }
    func updateUIView(_ scroll: Scroll, context: Context) {}
}
