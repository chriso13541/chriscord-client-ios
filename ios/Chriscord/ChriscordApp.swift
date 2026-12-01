import SwiftUI

@main
struct ChriscordApp: App {
    @State private var store = ChatStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .tint(store.palette.accent)
                .preferredColorScheme(store.palette.isLight ? .light : .dark)
                .task { await store.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { store.becameActive() }
                    if phase == .background { store.enteredBackground() }
                }
        }
    }
}

struct RootView: View {
    @Environment(ChatStore.self) private var store

    var body: some View {
        Group {
            switch store.phase {
            case .loading:
                ProgressView()
            case .needsAccount:
                OnboardingView()
            case .locked(let username):
                UnlockView(username: username)
            case .ready:
                ServerListView()
            }
        }
        .overlay(alignment: .top) { NoticeBanner() }
    }
}

/// Errors and server notices, shown briefly at the top.
struct NoticeBanner: View {
    @Environment(ChatStore.self) private var store

    var body: some View {
        if let text = store.notice {
            Text(text)
                .font(.callout)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
                .onTapGesture { store.notice = nil }
                .task(id: text) {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if store.notice == text { store.notice = nil }
                }
        }
    }
}
