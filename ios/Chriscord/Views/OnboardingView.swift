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
        NavigationStack {
            VStack(spacing: 22) {
                Spacer()
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 60))
                    .foregroundStyle(.tint)
                Text("Chriscord").font(.largeTitle.bold())
                Text("Use the same account as your computer: sign in with your chriscord.app account, or import an account key exported from the desktop app.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                Spacer()
                Button {
                    signingIn = true
                } label: {
                    Label("Sign in with chriscord.app", systemImage: "person.crop.circle.badge.checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    picking = true
                } label: {
                    Label("Import account key", systemImage: "key.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button("Create a new account instead") { creating = true }
                    .font(.callout)
            }
            .padding(24)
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
}

private struct PickedKey: Identifiable {
    let data: Data
    let name: String
    var id: String { name }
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
        NavigationStack {
            Form {
                Section {
                    SecureField("Passphrase", text: $passphrase)
                        .textContentType(.password)
                        .submitLabel(.go)
                        .onSubmit(go)
                    Toggle("Remember on this iPhone", isOn: $remember)
                } footer: {
                    Text(message)
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else {
                        Button(action, action: go).disabled(passphrase.isEmpty)
                    }
                }
            }
            .interactiveDismissDisabled(working)
        }
        .presentationDetents([.medium])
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
                self.error = error.localizedDescription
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

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Spacer()
                        PhotosPicker(selection: $photoItem, matching: .images) {
                            ZStack {
                                if let photo {
                                    Image(uiImage: photo).resizable().scaledToFill()
                                } else {
                                    Circle().fill(Color(.secondarySystemBackground))
                                    Image(systemName: "camera.fill").font(.title2).foregroundStyle(.secondary)
                                }
                            }
                            .frame(width: 88, height: 88)
                            .clipShape(Circle())
                        }
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }
                .onChange(of: photoItem) { _, item in
                    Task { photo = await loadImage(item) }
                }
                Section {
                    TextField("Username", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Passphrase", text: $passphrase)
                    SecureField("Confirm passphrase", text: $confirm)
                } footer: {
                    Text("This makes a separate identity from your desktop one. To be the same person on both, import your account key instead.")
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle("New account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else {
                        Button("Create") {
                            working = true
                            Task {
                                do {
                                    try await store.createAccount(username: username, passphrase: passphrase, remember: true)
                                    if let photo { await store.setProfilePicture(photo) }
                                    dismiss()
                                } catch { self.error = error.localizedDescription }
                                working = false
                            }
                        }
                        .disabled(username.trimmingCharacters(in: .whitespaces).isEmpty || passphrase.isEmpty || passphrase != confirm)
                    }
                }
            }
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
        NavigationStack {
            Form {
                Section {
                    SecureField("Passphrase", text: $passphrase)
                        .textContentType(.password)
                        .submitLabel(.go)
                        .onSubmit(unlock)
                    Toggle("Remember on this iPhone", isOn: $remember)
                } footer: {
                    Text("Your account key is encrypted on this iPhone. Unlocking takes a second.")
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
                Section {
                    Button(action: unlock) {
                        HStack {
                            Spacer()
                            if working { ProgressView() } else { Text("Unlock").bold() }
                            Spacer()
                        }
                    }
                    .disabled(passphrase.isEmpty || working)
                }
                Section {
                    Button("Use a different account", role: .destructive) { showForget = true }
                }
            }
            .navigationTitle(username.isEmpty ? "Welcome back" : "Hi, \(username)")
            .confirmationDialog("Remove this account from the iPhone?", isPresented: $showForget, titleVisibility: .visible) {
                Button("Remove account", role: .destructive) { store.forgetAccount() }
            } message: {
                Text("Your account stays on your computer; you can import it again.")
            }
        }
    }

    private func unlock() {
        guard !passphrase.isEmpty, !working else { return }
        working = true
        error = nil
        Task {
            do { try await store.unlock(passphrase: passphrase, remember: remember) }
            catch { self.error = error.localizedDescription }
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
        NavigationStack {
            Form {
                if let approval = store.cloudApproval {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Check your email", systemImage: "envelope.badge").font(.headline)
                            Text("This is the first time you're signing in on this iPhone. Open the link chriscord.app sent to \(approval.email ?? "your email") to confirm it's you.")
                                .foregroundStyle(.secondary)
                            ProgressView().frame(maxWidth: .infinity)
                        }
                        .padding(.vertical, 6)
                        Button("Cancel sign-in", role: .destructive) { store.cancelCloudSignIn() }
                    }
                } else {
                    Section {
                        TextField("Username", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                            .submitLabel(.go)
                            .onSubmit(signIn)
                        Toggle("Remember on this iPhone", isOn: $remember)
                    } footer: {
                        Text("Your password never leaves this iPhone — it unlocks your account here, like on a new computer. It also becomes this iPhone's passphrase for the account.")
                    }
                }
                if let error { Section { Text(error).foregroundStyle(.red) } }
            }
            .navigationTitle("chriscord.app")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if working { store.cancelCloudSignIn() }
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else {
                        Button("Sign in", action: signIn)
                            .disabled(username.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
                    }
                }
            }
            .interactiveDismissDisabled(working)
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
                self.error = error.localizedDescription
            }
            working = false
        }
    }
}
