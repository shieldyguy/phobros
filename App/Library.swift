import Photos
import SwiftUI

/// The app's front door: your library, Photos-style. Tap anything to play on it.
struct LibraryView: View {
    @StateObject private var editor = EditorModel()
    @State private var assets: [PHAsset] = []
    @State private var denied = false
    @State private var editing = false
    /// What the editor currently holds (asset id, or "fresh"). Going back never clears it.
    @State private var current: String?
    @State private var askDiscard = false
    @State private var showSync = false
    @State private var queued: (id: String, load: () async -> Base)?
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(assets, id: \.localIdentifier) { a in
                        Color.clear
                            .aspectRatio(1, contentMode: .fit)
                            .overlay { AssetThumb(asset: a) }
                            .overlay(alignment: .bottomTrailing) {
                                if a.mediaType == .video {
                                    Text(AssetThumb.format(a.duration))
                                        .font(Theme.font(12, bold: true))
                                        .monospacedDigit()
                                        .foregroundStyle(.white)
                                        .shadow(color: .black.opacity(0.6), radius: 2, y: 0.5)
                                        .padding(.trailing, 5).padding(.bottom, 4)
                                }
                            }
                            .overlay(alignment: .topTrailing) {
                                if a.localIdentifier == current && editor.canUndo {
                                    Circle().fill(Theme.now).frame(width: 9, height: 9).padding(6)
                                }
                            }
                            .clipped()
                            .contentShape(Rectangle())
                            .onTapGesture { open(a) }
                    }
                }
            }
            .background(Theme.sand)
            .navigationTitle("Phobros")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSync = true } label: { Image(systemName: "gearshape") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { request("fresh") { .none } } label: { Image(systemName: "camera") }
                }
            }
            .sheet(isPresented: $showSync, onDismiss: { if !editing { editor.quiet() } }) {
                SyncSheet(model: editor).presentationDetents([.medium])
            }
            .navigationDestination(isPresented: $editing) {
                EditorView(model: editor)
                    .navigationBarTitleDisplayMode(.inline)
            }
            .safeAreaInset(edge: .bottom) {
                if editor.canUndo && !editing {
                    Button { editing = true } label: {
                        Text("Resume")
                            .font(Theme.font(17, bold: true))
                            .foregroundStyle(Theme.now)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Theme.dune, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal).padding(.bottom, 6)
                }
            }
            .confirmationDialog("Discard your take?", isPresented: $askDiscard, titleVisibility: .visible) {
                Button("Discard", role: .destructive) {
                    if let q = queued { go(q.id, q.load) }
                    queued = nil
                }
                Button("Keep") {
                    queued = nil
                    editing = true
                }
            }
            .overlay {
                if denied {
                    ContentUnavailableView("Photos access needed", systemImage: "photo.on.rectangle",
                                           description: Text("Phobros plays along with the videos and photos in your library. Allow access in Settings > Phobros."))
                }
            }
        }
        .task { await loadLibrary() }
        .onChange(of: editing) { _, now in
            if !now { Task { await loadLibrary() } }
        }
    }

    private func open(_ a: PHAsset) {
        request(a.localIdentifier) { await Loader.asset(a) }
    }

    /// Reopening what you're working on resumes it. Only starting something else can
    /// clear a take, and that asks first.
    private func request(_ id: String, _ load: @escaping () async -> Base) {
        if id == current, id != "fresh" { editing = true; return }
        if editor.canUndo {
            queued = (id, load)
            askDiscard = true
            return
        }
        go(id, load)
    }

    private func go(_ id: String, _ load: @escaping () async -> Base) {
        current = id
        editing = true
        Task { await editor.open(load) }
    }

    private func loadLibrary() async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { denied = true; return }
        denied = false
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.predicate = NSPredicate(format: "mediaType == %d || mediaType == %d",
                                     PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        opts.fetchLimit = 600
        let result = PHAsset.fetchAssets(with: opts)
        var list: [PHAsset] = []
        result.enumerateObjects { a, _, _ in list.append(a) }
        assets = list
    }
}

struct AssetThumb: View {
    let asset: PHAsset
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Theme.dune
            }
        }
        .task(id: asset.localIdentifier) {
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .opportunistic
            opts.isNetworkAccessAllowed = true
            let size = CGSize(width: 300, height: 300)
            for await img in Self.images(for: asset, size: size, options: opts) {
                image = img
            }
        }
    }

    private static func images(for asset: PHAsset, size: CGSize, options: PHImageRequestOptions) -> AsyncStream<UIImage> {
        AsyncStream { cont in
            PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: options) { img, info in
                if let img { cont.yield(img) }
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if !degraded { cont.finish() }
            }
        }
    }

    static func format(_ d: TimeInterval) -> String {
        let s = Int(d.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
