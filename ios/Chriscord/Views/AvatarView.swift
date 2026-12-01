import SwiftUI
import UIKit

/// Profile pictures, fetched once per server connection and kept in memory.
@MainActor
final class AvatarCache {
    static let shared = AvatarCache()
    private var images: [String: UIImage] = [:]
    private var missing: Set<String> = []
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    func image(for username: String, core: Core) async -> UIImage? {
        if let img = images[username] { return img }
        if missing.contains(username) { return nil }
        if let t = inFlight[username] { return await t.value }
        let t = Task<UIImage?, Never> {
            // A nil (no picture) comes back from Go as a thrown "nil" error.
            let data = try? await background { try core.c.avatar(username) }
            return data.flatMap { UIImage(data: $0) }
        }
        inFlight[username] = t
        let img = await t.value
        inFlight[username] = nil
        if let img { images[username] = img } else { missing.insert(username) }
        return img
    }

    func invalidate(_ username: String) {
        images[username] = nil
        missing.remove(username)
    }

    func clear() {
        images = [:]
        missing = []
    }
}

struct AvatarView: View {
    let username: String
    var size: CGFloat = 38
    @Environment(ChatStore.self) private var store
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Circle().fill(Self.color(for: username))
                    Text(String(username.prefix(1)).uppercased())
                        .font(.system(size: size * 0.45, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: "\(username)#\(store.avatarVersions[username] ?? 0)") {
            image = await AvatarCache.shared.image(for: username, core: store.core)
            // Your own picture, even when not connected to a server.
            if image == nil, username == store.username, let data = store.core.c.ownAvatar() {
                image = UIImage(data: data)
            }
        }
    }

    static func color(for name: String) -> Color {
        let palette: [Color] = [.indigo, .teal, .orange, .pink, .purple, .green, .blue, .red]
        let sum = name.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return palette[abs(sum) % palette.count]
    }
}
