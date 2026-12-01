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
                // Picks up from the launch screen: same colour, the logo in
                // the same place (the middle of the whole screen), then a
                // spinner underneath while the account unlocks.
                ZStack {
                    Color("LaunchBackground")
                    Logo(size: 120, shadow: false)
                    Spinner(size: 24)
                        .offset(y: 100)
                }
                .ignoresSafeArea()
            case .needsAccount:
                OnboardingView()
            case .locked(let username):
                UnlockView(username: username)
            case .ready:
                HomeView()
            }
        }
        .overlay(alignment: .top) { NoticeBanner() }
    }
}

/// Errors and server notices, shown briefly at the top (the desktop's toast).
struct NoticeBanner: View {
    @Environment(ChatStore.self) private var store

    var body: some View {
        if let text = store.notice {
            Text(text)
                .font(.callout)
                .foregroundStyle(store.palette.text)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(store.palette.bgLight, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(store.palette.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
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
