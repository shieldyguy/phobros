import Photos
import SwiftUI

/// The app's front door: your library, Photos-style. Tap anything to play on it.
struct LibraryView: View {
    @StateObject private var editor = EditorModel()
    @State private var assets: [PHAsset] = []
    @State private var denied = false
    @State private var editing = false
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(assets, id: \.localIdentifier) { a in
                        Color.clear
                            .aspectRatio(1, contentMode: .fit)
                            .overlay { AssetThumb(asset: a) }
                            .clipped()
                            .contentShape(Rectangle())
                            .onTapGesture { open(a) }
                    }
                }
            }
            .navigationTitle("Phobros")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editing = true
                        Task { await editor.open { .none } }
                    } label: { Image(systemName: "camera") }
                }
            }
            .navigationDestination(isPresented: $editing) {
                EditorView(model: editor)
                    .navigationBarTitleDisplayMode(.inline)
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
        editing = true
        Task { await editor.open { await Loader.asset(a) } }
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
        ZStack(alignment: .bottomTrailing) {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color.gray.opacity(0.2)
            }
            if asset.mediaType == .video {
                Text(Self.format(asset.duration))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
                    .padding(5)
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

    private static func format(_ d: TimeInterval) -> String {
        let s = Int(d.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
