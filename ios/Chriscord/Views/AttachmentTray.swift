import SwiftUI
import UIKit
import Photos
import PhotosUI
import UniformTypeIdentifiers

/// Your photo library, as far as you've let Chriscord see it. Follows the
/// library live, so photos you add with "Select More Photos" show up at once.
@MainActor
@Observable
final class PhotoLibrary: NSObject, PHPhotoLibraryChangeObserver {
    var status: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    var assets: [PHAsset] = []
    @ObservationIgnored private var registered = false

    var canSee: Bool { status == .authorized || status == .limited }

    /// The system's own prompt: "Limit Access…", "Allow Full Access" or
    /// "Don't Allow".
    func requestAccess() async {
        status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        load()
    }

    func load() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard canSee else { assets = []; return }
        if !registered {
            PHPhotoLibrary.shared().register(self)
            registered = true
        }
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d",
                                     PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        opts.fetchLimit = 600
        let result = PHAsset.fetchAssets(with: opts)
        var out: [PHAsset] = []
        out.reserveCapacity(result.count)
        result.enumerateObjects { a, _, _ in out.append(a) }
        assets = out
    }

    /// With limited access: the system sheet for choosing which photos
    /// Chriscord can see.
    func selectMorePhotos() {
        guard let vc = UIApplication.shared.topViewController else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: vc) { [weak self] _ in
            Task { @MainActor in self?.load() }
        }
    }

    /// Full access can only be turned on in Settings.
    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.load() }
    }
}

extension UIApplication {
    var topViewController: UIViewController? {
        let scene = connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
            ?? connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.windows.first { $0.isKeyWindow }?.rootViewController
        while let next = vc?.presentedViewController { vc = next }
        return vc
    }
}

/// The + button's tray: your recent photos and videos to tap and send, plus
/// the system photo picker and Files.
struct AttachmentTray: View {
    let onPickAssets: ([PHAsset]) -> Void
    let onPickItems: ([PhotosPickerItem]) -> Void
    let onPickFiles: ([URL]) -> Void

    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var library = PhotoLibrary()
    @State private var selected: [String] = [] // asset ids, in the order tapped
    @State private var systemItems: [PhotosPickerItem] = []
    @State private var importingFiles = false
    @State private var manage = false

    private let maxPick = 10
    private let columns = [GridItem(.adaptive(minimum: 96), spacing: 2)]

    var body: some View {
        VStack(spacing: 0) {
            header
            if library.status == .limited { limitedBanner }
            content
            sourceBar
        }
        .background(store.palette.bgDark)
        .presentationBackground(store.palette.bgDark)
        .presentationCornerRadius(24)
        .chriscordModal(isPresented: $manage, title: "Photo access",
                        message: "Chriscord can only see the photos you've picked. Full access is turned on in Settings → Chriscord → Photos.",
                        actions: [ModalAction(label: "Select more photos") { library.selectMorePhotos() },
                                  ModalAction(label: "Allow full access", kind: .ghost) { library.openSettings() }])
        .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                onPickFiles(urls)
                dismiss()
            }
        }
        .onChange(of: systemItems) { _, items in
            guard !items.isEmpty else { return }
            onPickItems(items)
            dismiss()
        }
        .task {
            if library.status == .notDetermined {
                await library.requestAccess()
            } else {
                library.load()
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: Pieces

    /// Title and ✕, with Add (how many) once you've picked some.
    private var header: some View {
        HStack(spacing: 12) {
            Text("Attach").font(.headline).foregroundStyle(store.palette.textStrong)
            Spacer()
            if !selected.isEmpty {
                Button {
                    let byID = Dictionary(uniqueKeysWithValues: library.assets.map { ($0.localIdentifier, $0) })
                    onPickAssets(selected.compactMap { byID[$0] })
                    dismiss()
                } label: {
                    IconLabel("Add \(selected.count)", icon: "send", size: 16, spacing: 6)
                }
                .buttonStyle(.chriscord(.primary))
                .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
            CircleButton(icon: "close", label: "Close", size: 32) { dismiss() }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: selected.isEmpty)
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    @ViewBuilder private var content: some View {
        switch library.status {
        case .authorized, .limited:
            if library.assets.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Icon("photo_library", size: 40).foregroundStyle(store.palette.textMuted)
                    Text(library.status == .limited ? "You haven't picked any photos for Chriscord yet." : "No photos or videos yet.")
                        .foregroundStyle(store.palette.textMuted)
                    if library.status == .limited {
                        Button("Select photos") { library.selectMorePhotos() }.buttonStyle(.chriscord(.primary))
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 2) {
                        ForEach(library.assets, id: \.localIdentifier) { asset in
                            AssetCell(asset: asset, order: selected.firstIndex(of: asset.localIdentifier).map { $0 + 1 })
                                .onTapGesture { toggle(asset) }
                        }
                    }
                }
            }
        case .notDetermined:
            explainer(
                icon: "photo_library",
                title: "Send photos and videos",
                text: "Let Chriscord see your photos so you can pick them here. You choose: just the photos you select, or your whole library.",
                button: ("Continue", { Task { await library.requestAccess() } }))
        default: // denied / restricted
            explainer(
                icon: "hide_image",
                title: "Chriscord can't see your photos",
                text: "You can still pick photos below with the Photos picker, which doesn't need access. To use this grid, allow access in Settings → Chriscord → Photos.",
                button: ("Open Settings", { library.openSettings() }))
        }
    }

    private var limitedBanner: some View {
        HStack(spacing: 10) {
            Icon("add_photo_alternate", size: 20).foregroundStyle(store.palette.accent)
            Text("You've given Chriscord access to some of your photos.")
                .font(.footnote)
                .foregroundStyle(store.palette.text)
            Spacer(minLength: 4)
            Button("Manage") { manage = true }.buttonStyle(.chriscord(.link))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(store.palette.bgMid)
    }

    private var sourceBar: some View {
        HStack(spacing: 10) {
            PhotosPicker(selection: $systemItems, maxSelectionCount: maxPick, matching: .any(of: [.images, .videos])) {
                IconLabel("Photos", icon: "photo_library")
            }
            .buttonStyle(.chriscord(.ghost, large: true, fill: true))
            Button {
                importingFiles = true
            } label: {
                IconLabel("Files", icon: "folder_open")
            }
            .buttonStyle(.chriscord(.ghost, large: true, fill: true))
        }
        .padding(12)
        .background(store.palette.bgDark)
    }

    private func explainer(icon: String, title: String, text: String, button: (String, () -> Void)) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Icon(icon, size: 48).foregroundStyle(store.palette.accent)
            Text(title).font(.title3.bold()).foregroundStyle(store.palette.textStrong)
            Text(text).font(.callout).multilineTextAlignment(.center).foregroundStyle(store.palette.textMuted)
            Button(button.0, action: button.1).buttonStyle(.chriscord(.primary, large: true))
            Spacer()
        }
        .padding(.horizontal, 28)
        .frame(maxWidth: .infinity)
    }

    private func toggle(_ asset: PHAsset) {
        if let i = selected.firstIndex(of: asset.localIdentifier) {
            selected.remove(at: i)
        } else if selected.count < maxPick {
            selected.append(asset.localIdentifier)
        } else {
            store.notice = "Up to \(maxPick) at a time"
        }
    }
}

/// One square in the grid: its thumbnail, a duration for videos, and the
/// number it was picked in.
private struct AssetCell: View {
    let asset: PHAsset
    let order: Int?
    @Environment(ChatStore.self) private var store
    @State private var image: UIImage?

    var body: some View {
        store.palette.bgMid
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if asset.mediaType == .video {
                    Text(Self.duration(asset.duration))
                        .font(.caption2.monospacedDigit().bold())
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(5)
                }
            }
            .overlay(alignment: .topTrailing) {
                ZStack {
                    Circle().fill(order == nil ? Color.black.opacity(0.25) : store.palette.accent)
                    Circle().strokeBorder(.white, lineWidth: 1.5)
                    if let order { Text("\(order)").font(.caption2.bold()).foregroundStyle(.white) }
                }
                .frame(width: 22, height: 22)
                .padding(6)
            }
            .overlay {
                if order != nil { Rectangle().strokeBorder(store.palette.accent, lineWidth: 3) }
            }
            .contentShape(Rectangle())
            .task(id: asset.localIdentifier) { image = await Self.thumbnail(asset) }
    }

    static func thumbnail(_ asset: PHAsset) async -> UIImage? {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        return await withCheckedContinuation { cont in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 240, height: 240),
                                                  contentMode: .aspectFill, options: opts) { img, _ in
                cont.resume(returning: img)
            }
        }
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
