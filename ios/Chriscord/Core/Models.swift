import Foundation
import UIKit
import Photos

// The JSON shapes the Go core hands over (see core/client.go and core/e2ee.go).

struct SavedServer: Codable, Identifiable, Hashable {
    var domain: String
    var serverKey: String
    var displayName: String
    var lastUsername: String
    var customName: String?

    var id: String { domain }
    var name: String {
        if let c = customName, !c.isEmpty { return c }
        return displayName.isEmpty ? domain : displayName
    }

    enum CodingKeys: String, CodingKey {
        case domain
        case serverKey = "server_key"
        case displayName = "display_name"
        case lastUsername = "last_username"
        case customName = "custom_name"
    }
}

struct Board: Codable, Identifiable, Hashable {
    var id: String
    var roomID: String
    var name: String
    var isPrivate: Bool

    enum CodingKeys: String, CodingKey {
        case id, name
        case roomID = "room_id"
        case isPrivate = "is_private"
    }
}

struct Room: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var isPrivate: Bool
    var roomType: String
    var boards: [Board]

    var isVoice: Bool { roomType == "voice" }

    enum CodingKeys: String, CodingKey {
        case id, name, boards
        case isPrivate = "is_private"
        case roomType = "room_type"
    }
}

struct Attachment: Codable, Hashable {
    /// For opening it (ChatStore.fileURL); nil/"" if it can't be opened.
    var id: String?
    var name: String
    var mime: String
    var size: Int64?
    var encrypted: Bool?
    var missing: Bool?

    var isImage: Bool { mime.hasPrefix("image/") }
    var isVideo: Bool { mime.hasPrefix("video/") }
    /// Shown in the media viewer (rather than opened as a file).
    var isMedia: Bool { (isImage || isVideo) && canOpen }
    var canOpen: Bool { !(id ?? "").isEmpty && missing != true }
}

struct Reaction: Codable, Hashable {
    var emoji: String
    var count: Int
    var users: [String]?
}

struct ReplyPreview: Codable, Hashable {
    var id: String
    var username: String
    var content: String
    var deleted: Bool
}

struct Message: Codable, Identifiable, Hashable {
    var id: String
    var boardID: String
    var username: String
    var displayName: String
    var content: String
    /// "" plain, "ok" decrypted, "locked" waiting for a key, "error", "forged".
    var e2ee: String
    var createdAt: String
    var edited: Bool
    var pinned: Bool
    var kind: String?
    var attachments: [Attachment]
    var reactions: [Reaction]?
    var reply: ReplyPreview?
    var linkTitle: String?

    enum CodingKeys: String, CodingKey {
        case id, username, content, e2ee, edited, pinned, kind, attachments, reactions, reply
        case boardID = "board_id"
        case displayName = "display_name"
        case createdAt = "created_at"
        case linkTitle = "link_title"
    }

    var date: Date { Message.parseDate(createdAt) ?? .distantPast }
    var isLocked: Bool { e2ee == "locked" }
    var isProblem: Bool { e2ee == "error" || e2ee == "forged" }

    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let plain = ISO8601DateFormatter()

    static func parseDate(_ s: String) -> Date? {
        fractional.date(from: s) ?? plain.date(from: s)
    }
}

struct HistoryEvent: Codable {
    var boardID: String
    var messages: [Message]
    enum CodingKeys: String, CodingKey {
        case boardID = "board_id"
        case messages
    }
}

struct EditEvent: Codable {
    var id: String
    var boardID: String
    var content: String
    var e2ee: String
    enum CodingKeys: String, CodingKey {
        case id, content, e2ee
        case boardID = "board_id"
    }
}

struct DeleteEvent: Codable {
    var id: String
    var boardID: String
    enum CodingKeys: String, CodingKey {
        case id
        case boardID = "board_id"
    }
}

struct TypingEvent: Codable {
    var username: String
    var typing: Bool
}

struct ServerInfo: Codable {
    var name: String
    var requiresKey: Bool
    var description: String?
    enum CodingKeys: String, CodingKey {
        case name, description
        case requiresKey = "requires_key"
    }
}

struct CloudApproval: Codable {
    var email: String?
    var expiresIn: Int?
    enum CodingKeys: String, CodingKey {
        case email
        case expiresIn = "expires_in"
    }
}

/// An attachment on its way into the next message.
struct PendingAttachment: Identifiable, Equatable {
    enum State: Equatable {
        case preparing          // converting (HEIC → JPEG, video → MP4) or fetching from iCloud
        case uploading
        case done
        case failed(String)
    }
    let id: String              // also the Go core's upload id
    var name: String
    var isVideo: Bool
    var thumbnail: UIImage?
    var progress: Double = 0
    var state: State = .preparing

    static func thumbnail(_ asset: PHAsset) async -> UIImage? {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = true
        return await withCheckedContinuation { cont in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 160, height: 160),
                                                  contentMode: .aspectFill, options: opts) { img, _ in
                cont.resume(returning: img)
            }
        }
    }
}

struct InviteLink: Codable {
    var base: String
    var code: String
    var signed: Bool
}

extension Decodable {
    static func decode(_ json: String) -> Self? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}
