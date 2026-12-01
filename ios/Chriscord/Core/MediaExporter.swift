import Foundation
import UIKit
import Photos
import PhotosUI
import SwiftUI
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import CoreTransferable

/// Turns what you picked into files friends' desktops can show inline:
/// - HEIC photos → JPEG (Chromium can't show HEIC), turned upright, at most
///   4096px on the long side. PNG, JPEG and GIF (animated) go as they are.
/// - Videos → H.264 MP4 at up to 1080p (iPhones record HEVC .mov, which
///   most desktops can't play inline). Like the desktop app, the
///   converting happens on the sender's side.
enum MediaExporter {
    static func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("outgoing", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func tempURL(_ name: String) -> URL {
        let dir = tempDir().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(ChatStore.safeName(name))
    }

    private static func baseName(_ name: String) -> String {
        (name as NSString).deletingPathExtension.isEmpty ? "file" : (name as NSString).deletingPathExtension
    }

    // MARK: Photos library (the in-app grid)

    static func originalName(_ asset: PHAsset) -> String {
        PHAssetResource.assetResources(for: asset).first?.originalFilename
            ?? (asset.mediaType == .video ? "video.mov" : "photo.jpg")
    }

    static func export(_ asset: PHAsset) async throws -> (URL, String) {
        let name = originalName(asset)
        if asset.mediaType == .video {
            return try await exportVideo(asset, name: name)
        }
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true // it may be in iCloud
        opts.deliveryMode = .highQualityFormat
        opts.version = .current
        let (data, uti): (Data, String?) = try await withCheckedThrowingContinuation { cont in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: opts) { data, uti, _, info in
                if let data { cont.resume(returning: (data, uti)) } else {
                    cont.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? CocoaError(.fileReadUnknown))
                }
            }
        }
        return try exportImageData(data, type: uti.flatMap { UTType($0) }, name: name)
    }

    private static func exportVideo(_ asset: PHAsset, name: String) async throws -> (URL, String) {
        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        let avAsset: AVAsset = try await withCheckedThrowingContinuation { cont in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { av, _, info in
                if let av { cont.resume(returning: av) } else {
                    cont.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? CocoaError(.fileReadUnknown))
                }
            }
        }
        return try await transcode(avAsset, name: name)
    }

    // MARK: Converting

    static func exportImageData(_ data: Data, type: UTType?, name: String) throws -> (URL, String) {
        let keep: [UTType] = [.jpeg, .png, .gif]
        if let type, keep.contains(where: { type.conforms(to: $0) }) {
            let ext = type.preferredFilenameExtension ?? "jpg"
            let out = tempURL(baseName(name) + "." + ext)
            try data.write(to: out)
            return (out, out.lastPathComponent)
        }
        // HEIC and anything else: an upright JPEG.
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 4096,
              ] as CFDictionary),
              let jpeg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.9) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let out = tempURL(baseName(name) + ".jpg")
        try jpeg.write(to: out)
        return (out, out.lastPathComponent)
    }

    static func transcode(_ asset: AVAsset, name: String) async throws -> (URL, String) {
        let out = tempURL(baseName(name) + ".mp4")
        let preset = AVAssetExportPreset1920x1080 // H.264
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw NSError(domain: "chriscord", code: 2, userInfo: [NSLocalizedDescriptionKey: "This video can't be converted"])
        }
        session.shouldOptimizeForNetworkUse = true
        try await session.export(to: out, as: .mp4)
        return (out, out.lastPathComponent)
    }

    // MARK: The system photo picker (needs no permission)

    static func export(_ item: PhotosPickerItem) async throws -> (URL, String) {
        if item.supportedContentTypes.contains(where: { $0.conforms(to: .movie) }) {
            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else { throw CocoaError(.fileReadUnknown) }
            return try await transcode(AVURLAsset(url: movie.url), name: movie.url.lastPathComponent)
        }
        guard let data = try await item.loadTransferable(type: Data.self) else { throw CocoaError(.fileReadUnknown) }
        let type = item.supportedContentTypes.first
        return try exportImageData(data, type: type, name: "photo." + (type?.preferredFilenameExtension ?? "jpg"))
    }

    // MARK: Files (sent as they are)

    /// Bytes (a pasted picture) written out to send.
    static func export(data: Data, name: String) throws -> (URL, String) {
        let out = tempURL(name)
        try data.write(to: out)
        return (out, name)
    }

    static func export(fileAt url: URL) throws -> (URL, String) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let out = tempURL(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: out)
        return (out, url.lastPathComponent)
    }
}

/// A video handed over by the system picker, copied somewhere we can read it.
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dir = MediaExporter.tempDir().appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let copy = dir.appendingPathComponent(received.file.lastPathComponent)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}
