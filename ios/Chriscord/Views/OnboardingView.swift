import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// First launch: bring your desktop account over (or make a new one).
struct OnboardingView: View {
    @Environment(ChatStore.self) private var store
    @State private var picking = false
    @State private var keyData: Data?
    @State private var keyName = ""
    @State private var creating = false
    @State private var signingIn = false

    var body: some View {
        let p = store.palette
        VStack(spacing: 18) {
            Spacer()
            Logo(size: 96)
            Text("Chriscord")
                .font(.largeTitle.weight(.heavy))
                .foregroundStyle(p.textStrong)
            Text("Use the same account as your computer: sign in with your chriscord.app account, or import an account key exported from the desktop app.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(p.textMuted)
                .padding(.horizontal, 8)
            Spacer()
            Button { signingIn = true } label: { IconLabel("Sign in with chriscord.app", icon: "login", size: 20) }
                .buttonStyle(.chriscord(.primary, large: true, fill: true))
            Button { picking = true } label: { IconLabel("Import account key", icon: "key", size: 20) }
                .buttonStyle(.chriscord(.ghost, large: true, fill: true))
            Button("Create a new account instead") { creating = true }
                .buttonStyle(.chriscord(.link))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeBackground(kind: .panel))
        .fileImporter(isPresented: $picking, allowedContentTypes: [.zip, .data]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                keyData = try Data(contentsOf: url)
                keyName = url.lastPathComponent
            } catch {
                store.notice = "Couldn't read that file: \(error.localizedDescription)"
            }
        }
        .sheet(item: Binding(
            get: { keyData.map { PickedKey(data: $0, name: keyName) } },
            set: { if $0 == nil { keyData = nil } }
        )) { key in
            PassphraseSheet(title: "Unlock \(key.name)",
                            message: "Enter the passphrase you set for this account on your computer.",
                            action: "Import") { pass, remember in
                try await store.importAccount(data: key.data, passphrase: pass, remember: remember)
            }
        }
        .sheet(isPresented: $creating) { CreateAccountSheet() }
        .sheet(isPresented: $signingIn) { CloudSignInSheet() }
    }
}

/// The Chriscord logo (the app icon), rounded.
struct Logo: View {
    var size: CGFloat = 80
    var shadow = true
    var body: some View {
        Image("Logo")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.24))
            .shadow(color: .black.opacity(shadow ? 0.35 : 0), radius: 14, y: 6)
            .accessibilityHidden(true)
    }
}

private struct PickedKey: Identifiable {
    let data: Data
    let name: String
    var id: String { name }
}

/// A sheet laid out the Chriscord way: its title and ✕, then a form that
/// scrolls.
struct FormSheet<Content: View>: View {
    let title: String
    var working = false
    var onClose: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let p = store.palette
        VStack(spacing: 0) {
            SheetHeader(title: title) { onClose?(); dismiss() }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { content() }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(p.bgDark)
        .presentationBackground(p.bgDark)
        .presentationCornerRadius(24)
        .interactiveDismissDisabled(working)
    }
}

/// Asks for a passphrase and runs `submit` with it; shows its error if any.
struct PassphraseSheet: View {
    let title: String
    let message: String
    let action: String
    let submit: (String, Bool) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var passphrase = ""
    @State private var remember = true
    @State private var working = false
    @State private var error: String?

    var body: some View {
        FormSheet(title: title, working: working) {
            InputField(label: "Passphrase", text: $passphrase, secure: true, contentType: .password,
                       submitLabel: .go, onSubmit: go)
            ToggleRow(label: "Remember on this iPhone", isOn: $remember)
            FieldNote(message)
            if let error { ErrorBox(error) }
            Button(action: go) { WorkingLabel(text: action, working: working) }
                .buttonStyle(.chriscord(.primary, large: true, fill: true))
                .disabled(passphrase.isEmpty || working)
        }
        .presentationDetents([.medium, .large])
    }

    private func go() {
        guard !passphrase.isEmpty, !working else { return }
        working = true
        error = nil
        Task {
            do {
                try await submit(passphrase, remember)
                dismiss()
            } catch {
                withAnimation { self.error = error.localizedDescription }
            }
            working = false
        }
    }
}

struct CreateAccountSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var passphrase = ""
    @State private var confirm = ""
    @State private var working = false
    @State private var error: String?
    @State private var photoItem: PhotosPickerItem?
    @State private var photo: UIImage?

    private var ready: Bool {
        !username.trimmingCharacters(in: .whitespaces).isEmpty && !passphrase.isEmpty && passphrase == confirm
    }

    var body: some View {
        let p = store.palette
        FormSheet(title: "New account", working: working) {
            HStack {
                Spacer()
                PhotosPicker(selection: $photoItem, matching: .images) {
                    ZStack {
                        if let photo {
                            Image(uiImage: photo).resizable().scaledToFill()
                        } else {
                            Circle().fill(p.bgMid)
                            Icon("photo_camera", size: 30).foregroundStyle(p.textMuted)
                        }
                    }
                    .frame(width: 92, height: 92)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(p.border, lineWidth: 1))
                    .overlay(alignment: .bottomTrailing) {
                        Icon("add", size: 18)
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(p.accent, in: Circle())
                            .overlay(Circle().strokeBorder(p.bgDark, lineWidth: 3))
                    }
                }
                .buttonStyle(ChromePressStyle())
                .accessibilityLabel("Choose a profile picture")
                Spacer()
            }
            .onChange(of: photoItem) { _, item in
                Task { photo = await loadImage(item) }
            }
            InputField(label: "Username", text: $username, contentType: .username)
            InputField(label: "Passphrase", text: $passphrase, secure: true, contentType: .newPassword)
            InputField(label: "Confirm passphrase", text: $confirm, secure: true, contentType: .newPassword,
                       submitLabel: .go, onSubmit: create)
            if !confirm.isEmpty, passphrase != confirm {
                FieldNote("The passphrases don’t match yet.")
            }
            FieldNote("This makes a separate identity from your desktop one. To be the same person on both, import your account key instead.")
            if let error { ErrorBox(error) }
            Button(action: create) { WorkingLabel(text: "Create account", working: working) }
                .buttonStyle(.chriscord(.primary, large: true, fill: true))
                .disabled(!ready || working)
        }
    }

    private func create() {
        guard ready, !working else { return }
        working = true
        error = nil
        Task {
            do {
                try await store.createAccount(username: username, passphrase: passphrase, remember: true)
                if let photo { await store.setProfilePicture(photo) }
                dismiss()
            } catch { withAnimation { self.error = error.localizedDescription } }
            working = false
        }
    }
}

struct UnlockView: View {
    let username: String
    @Environment(ChatStore.self) private var store
    @State private var passphrase = ""
    @State private var remember = true
    @State private var working = false
    @State private var error: String?
    @State private var showForget = false

    var body: some View {
        let p = store.palette
        ScrollView {
            VStack(spacing: 16) {
                Logo(size: 80).padding(.top, 60)
                Text(username.isEmpty ? "Welcome back" : "Hi, \(username)")
                    .font(.title.weight(.heavy))
                    .foregroundStyle(p.textStrong)
                Text("Your account key is encrypted on this iPhone. Unlocking takes a second.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(p.textMuted)
                VStack(alignment: .leading, spacing: 16) {
                    InputField(label: "Passphrase", text: $passphrase, secure: true, contentType: .password,
                               submitLabel: .go, onSubmit: unlock)
                    ToggleRow(label: "Remember on this iPhone", isOn: $remember)
                    if let error { ErrorBox(error) }
                    Button(action: unlock) { WorkingLabel(text: "Unlock", icon: "lock_open", working: working) }
                        .buttonStyle(.chriscord(.primary, large: true, fill: true))
                        .disabled(passphrase.isEmpty || working)
                }
                .padding(18)
                .background(p.bgDark.opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(p.border, lineWidth: 1))
                .padding(.top, 8)
                Button { showForget = true } label: {
                    Text("Use a different account").foregroundStyle(Color.ccRed)
                }
                .buttonStyle(.chriscord(.link))
            }
            .padding(24)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeBackground(kind: .panel))
        .chriscordConfirm(isPresented: $showForget, title: "Remove this account from the iPhone?",
                          message: "Your account stays on your computer. You can import it again.",
                          confirm: "Remove account", destructive: true) {
            store.forgetAccount()
        }
    }

    private func unlock() {
        guard !passphrase.isEmpty, !working else { return }
        working = true
        error = nil
        Task {
            do { try await store.unlock(passphrase: passphrase, remember: remember) }
            catch { withAnimation { self.error = error.localizedDescription } }
            working = false
        }
    }
}

func loadImage(_ item: PhotosPickerItem?) async -> UIImage? {
    guard let item, let data = try? await item.loadTransferable(type: Data.self) else { return nil }
    return UIImage(data: data)
}

/// Sign in with a chriscord.app online account, like on a new computer.
struct CloudSignInSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var username = ""
    @State private var password = ""
    @State private var remember = true
    @State private var working = false
    @State private var error: String?

    var body: some View {
        let p = store.palette
        FormSheet(title: "Sign in with chriscord.app", working: working,
                  onClose: { if working { store.cancelCloudSignIn() } }) {
            if let approval = store.cloudApproval {
                VStack(alignment: .leading, spacing: 12) {
                    IconLabel("Check your email", icon: "mark_email_unread", size: 22)
                        .font(.headline)
                        .foregroundStyle(p.textStrong)
                    Text("This is the first time you're signing in on this iPhone. Open the link chriscord.app sent to \(approval.email ?? "your email") to confirm it's you.")
                        .font(.subheadline)
                        .foregroundStyle(p.textMuted)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Spinner(size: 26)
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }
                .padding(16)
                .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
                Button("Cancel sign-in") { store.cancelCloudSignIn() }
                    .buttonStyle(.chriscord(.ghost, large: true, fill: true))
            } else {
                InputField(label: "Username", text: $username, contentType: .username)
                InputField(label: "Password", text: $password, secure: true, contentType: .password,
                           submitLabel: .go, onSubmit: signIn)
                ToggleRow(label: "Remember on this iPhone", isOn: $remember)
                FieldNote("Your password never leaves this iPhone. It unlocks your account here, like on a new computer, and becomes this iPhone's passphrase for the account.")
                if let error { ErrorBox(error) }
                Button(action: signIn) { WorkingLabel(text: "Sign in", icon: "login", working: working) }
                    .buttonStyle(.chriscord(.primary, large: true, fill: true))
                    .disabled(username.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty || working)
            }
        }
    }

    private func signIn() {
        guard !working, !password.isEmpty else { return }
        working = true
        error = nil
        Task {
            do {
                try await store.cloudSignIn(username: username, password: password, remember: remember)
                dismiss()
            } catch {
                withAnimation { self.error = error.localizedDescription }
            }
            working = false
        }
    }
}
