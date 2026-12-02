import SwiftUI

// Settings → Storage & Data: what's kept on this iPhone (message history,
// attachments) and what loads by itself on mobile data. DataSettings.swift
// has the rules; core/historycache.go and core/chunkcache.go do the keeping.

struct StorageSettingsPage: View {
    @Environment(ChatStore.self) private var store
    @State private var confirmHistory = false
    @State private var confirmMedia = false
    @State private var clearing = false

    var body: some View {
        @Bindable var data = store.data
        let p = store.palette
        VStack(alignment: .leading, spacing: 16) {
            networkNow

            SettingsSection("On mobile data") {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 10) {
                        Icon("image", size: 20).foregroundStyle(p.accent)
                        Text("Pictures show as a card with their size, and load when you tap them. Ones you’ve already loaded show straight away.")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    divider
                    ToggleRow(label: "Load video and file previews automatically", isOn: $data.cellularPreviews,
                              detail: "A frame from each video, and the start of text files and PDFs. Off: they load when you tap. Tapping a video always plays it.")
                    divider
                    ToggleRow(label: "Load older messages ahead", isOn: $data.cellularPreload,
                              detail: "While you scroll up, the next page of older messages is fetched before you reach it, so scrolling doesn’t stop. A page is a few tens of KB.")
                    FieldNote("On Wi-Fi, pictures and previews load by themselves as they come on screen (not ones you scroll straight past). With iOS’s Low Data Mode on (Wi-Fi or mobile data), only what you open loads, and nothing is fetched ahead or checked again.")
                }
            }

            SettingsSection("Message history") {
                VStack(alignment: .leading, spacing: 14) {
                    ToggleRow(label: "Keep message history on this iPhone",
                              isOn: Binding(get: { data.keepHistory }, set: { on in
                                  data.keepHistory = on
                                  if !on { Task { await store.clearHistoryCache() } }
                              }),
                              detail: "Channels open straight away and scrolling back costs no data. Messages stay end-to-end encrypted, and the files are sealed with a key from your account.")
                    if data.keepHistory {
                        divider
                        usageRow("Using", bytes: data.historyBytes, limitMB: data.historyLimitMB)
                        LimitPicker(choices: DataSettings.historyChoices, selection: $data.historyLimitMB)
                        FieldNote("Past the limit, the channels you haven’t opened for longest go first. On Wi-Fi, kept messages are checked with the server after 10 minutes when you scroll to them, and on mobile data after a day, so edits and deletions show.")
                        Button("Clear message history") { confirmHistory = true }
                            .buttonStyle(.chriscord(.ghost, fill: true))
                            .disabled(clearing)
                    }
                }
            }

            SettingsSection("Pictures, videos and files") {
                VStack(alignment: .leading, spacing: 14) {
                    usageRow("Using", bytes: data.mediaBytes, limitMB: data.mediaLimitMB)
                    LimitPicker(choices: DataSettings.mediaChoices, selection: $data.mediaLimitMB)
                    FieldNote("What’s been loaded is kept, so pictures you’ve seen show again without the network, and a video you watched on Wi-Fi plays again on mobile data or with no signal (kept still encrypted). Half the limit is for pictures and files, half for videos. Past it, what you opened longest ago goes first. iOS may also clear it when the iPhone is low on space.")
                    Button("Clear pictures, videos and files") { confirmMedia = true }
                        .buttonStyle(.chriscord(.ghost, fill: true))
                        .disabled(clearing)
                }
            }
        }
        .foregroundStyle(p.text)
        .task { await store.refreshCacheUsage() }
        .chriscordConfirm(isPresented: $confirmHistory, title: "Clear kept message history?",
                          message: "Channels load from the server again. Nothing is deleted from the server.",
                          confirm: "Clear", destructive: true) {
            clearing = true
            Task { await store.clearHistoryCache(); clearing = false }
        }
        .chriscordConfirm(isPresented: $confirmMedia, title: "Clear kept pictures, videos and files?",
                          message: "They load from the server again when you open them. Nothing is deleted from the server.",
                          confirm: "Clear", destructive: true) {
            clearing = true
            Task { await store.clearMediaCache(); clearing = false }
        }
    }

    /// Which network the phone's on, and what that means right now.
    private var networkNow: some View {
        let net = store.network
        let p = store.palette
        let (icon, title, text): (String, String, String) = {
            if !net.online { return ("signal_cellular_alt", "No connection", "What’s kept on this iPhone still shows.") }
            if net.constrained { return ("signal_cellular_alt", "Low Data Mode is on", "Only what you open loads.") }
            if net.expensive { return ("signal_cellular_alt", "On mobile data", "Pictures load when you tap them.") }
            return ("public", net.interface == .wired ? "On a wired network" : "On Wi-Fi", "Everything loads by itself.")
        }()
        return HStack(spacing: 12) {
            Icon(icon, size: 22).foregroundStyle(p.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(p.textStrong)
                Text(text).font(.caption).foregroundStyle(p.textMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
    }

    private var divider: some View {
        Rectangle().fill(store.palette.border).frame(height: 1)
    }

    private func usageRow(_ label: String, bytes: Int64, limitMB: Int) -> some View {
        let p = store.palette
        let limit = Int64(limitMB) << 20
        let fraction = limit > 0 ? min(1, Double(bytes) / Double(limit)) : 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                FieldLabel(label)
                Spacer()
                Text("\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(p.textMuted)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(p.bgLight)
                    Capsule().fill(p.accent).frame(width: max(fraction > 0 ? 6 : 0, g.size.width * fraction))
                }
            }
            .frame(height: 8)
            .animation(.easeOut(duration: 0.3), value: fraction)
        }
    }
}

/// A row of sizes to pick from (the limit), like the desktop's chips.
struct LimitPicker: View {
    let choices: [Int] // MB
    @Binding var selection: Int
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        HStack(spacing: 6) {
            ForEach(choices, id: \.self) { mb in
                let on = mb == selection
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    selection = mb
                } label: {
                    Text(Self.label(mb))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(on ? Color.white : p.text)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background(on ? p.accent : p.bgLight, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Limit \(Self.label(mb))")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    static func label(_ mb: Int) -> String {
        mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB"
    }
}

/// A titled card on a settings page.
struct SettingsSection<Content: View>: View {
    let title: String
    let content: Content
    @Environment(ChatStore.self) private var store

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).foregroundStyle(p.textStrong)
            content
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
