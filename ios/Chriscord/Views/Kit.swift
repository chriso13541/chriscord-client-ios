import SwiftUI

// Chriscord's own controls, drawn like the desktop's (its CSS in
// frontend/index.html) instead of iOS's: Material Symbols icons, the
// desktop's spinner, switch, buttons, inputs, tabs and modal.

// MARK: - Colours

/// The desktop's fixed colours (its --red, --red-light, --green, --yellow).
extension Color {
    static let ccRed = Color(hex: "#f04747")
    static let ccRedLight = Color(hex: "#f47373")
    static let ccGreen = Color(hex: "#43b581")
    static let ccYellow = Color(hex: "#faa61a")
}

// MARK: - Icons

/// A Material Symbols icon (Outlined, weight 400), the same set and
/// version as the desktop's sprite. Names are Material's: "close", "send",
/// "sports_esports"… They live in Assets.xcassets/Icons as mi-<name>.
struct Icon: View {
    let name: String
    var size: CGFloat = 20

    init(_ name: String, size: CGFloat = 20) {
        self.name = name
        self.size = size
    }

    var body: some View {
        Image("mi-\(name)")
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// An icon then text, in place of iOS's Label.
struct IconLabel: View {
    let text: String
    let icon: String
    var size: CGFloat = 18
    var spacing: CGFloat = 8

    init(_ text: String, icon: String, size: CGFloat = 18, spacing: CGFloat = 8) {
        self.text = text
        self.icon = icon
        self.size = size
        self.spacing = spacing
    }

    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            Icon(icon, size: size)
            Text(text)
        }
    }
}

// MARK: - Spinner

/// The desktop's spinner: a ring with an accent arc going round.
struct Spinner: View {
    var size: CGFloat = 20
    /// The arc's colour (default the accent); the ring is a faint version.
    var color: Color? = nil
    @Environment(ChatStore.self) private var store
    @State private var turning = false

    var body: some View {
        let c = color ?? store.palette.accent
        let line = max(2, size / 9)
        ZStack {
            Circle().stroke(color == nil ? store.palette.border : c.opacity(0.25), lineWidth: line)
            Circle()
                .trim(from: 0, to: 0.25)
                .stroke(c, style: StrokeStyle(lineWidth: line, lineCap: .round))
                .rotationEffect(.degrees(turning ? 360 : 0))
        }
        .frame(width: size, height: size)
        .onAppear {
            withAnimation(.linear(duration: 0.7).repeatForever(autoreverses: false)) { turning = true }
        }
        .accessibilityLabel("Loading")
    }
}

// MARK: - Switch

/// The desktop's switch: a pill that goes green, with a white knob.
struct ChriscordToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        SwitchBody(configuration: configuration)
    }

    private struct SwitchBody: View {
        let configuration: Configuration
        @Environment(ChatStore.self) private var store
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let p = store.palette
            let on = configuration.isOn
            Button {
                UISelectionFeedbackGenerator().selectionChanged()
                withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) { configuration.isOn.toggle() }
            } label: {
                HStack(spacing: 12) {
                    configuration.label
                        .foregroundStyle(p.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    ZStack(alignment: on ? .trailing : .leading) {
                        Capsule()
                            .fill(on ? Color.ccGreen : p.bgLight)
                            .overlay(Capsule().strokeBorder(on ? Color.ccGreen : p.border, lineWidth: 1))
                        Circle()
                            .fill(.white)
                            .padding(3)
                            .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
                    }
                    .frame(width: 46, height: 28)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(enabled ? 1 : 0.45)
            .accessibilityValue(on ? "On" : "Off")
        }
    }
}

extension ToggleStyle where Self == ChriscordToggleStyle {
    static var chriscord: ChriscordToggleStyle { ChriscordToggleStyle() }
}

// MARK: - Buttons

/// The desktop's buttons: accent (primary), grey (ghost), red (danger), or
/// just accent-coloured text (link).
struct ChriscordButtonStyle: ButtonStyle {
    enum Kind { case primary, ghost, danger, link }
    var kind: Kind = .primary
    /// Taller, for a screen's main actions.
    var large = false
    /// As wide as it can be.
    var fill = false

    func makeBody(configuration: Configuration) -> some View {
        StyledButton(configuration: configuration, kind: kind, large: large, fill: fill)
    }

    // Not "Body": that name is ButtonStyle's own (the view makeBody returns).
    private struct StyledButton: View {
        let configuration: Configuration
        let kind: Kind
        let large: Bool
        let fill: Bool
        @Environment(ChatStore.self) private var store
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            let p = store.palette
            let pressed = configuration.isPressed
            let bg: Color = switch kind {
            case .primary: p.accent
            case .ghost: p.bgLight
            case .danger: Color.ccRed
            case .link: .clear
            }
            let fg: Color = switch kind {
            case .primary, .danger: .white
            case .ghost: p.text
            case .link: p.accent
            }
            configuration.label
                .font(large ? .body.weight(.semibold) : .subheadline.weight(.semibold))
                .foregroundStyle(fg)
                .padding(.horizontal, kind == .link ? 4 : (large ? 18 : 14))
                .padding(.vertical, kind == .link ? 6 : (large ? 14 : 9))
                .frame(maxWidth: fill ? .infinity : nil)
                .background(bg, in: RoundedRectangle(cornerRadius: large ? 10 : 8))
                .brightness(pressed && kind != .link ? 0.08 : 0)
                .opacity(enabled ? (pressed && kind == .link ? 0.6 : 1) : 0.45)
                .scaleEffect(pressed ? 0.97 : 1)
                .animation(.easeOut(duration: 0.12), value: pressed)
                .contentShape(Rectangle())
        }
    }
}

extension ButtonStyle where Self == ChriscordButtonStyle {
    static func chriscord(_ kind: ChriscordButtonStyle.Kind = .primary, large: Bool = false, fill: Bool = false) -> ChriscordButtonStyle {
        ChriscordButtonStyle(kind: kind, large: large, fill: fill)
    }
}

/// A button's label that turns into a spinner while working.
struct WorkingLabel: View {
    let text: String
    var icon: String? = nil
    let working: Bool

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                if let icon { Icon(icon, size: 20) }
                Text(text)
            }
            .opacity(working ? 0 : 1)
            if working { Spinner(size: 18, color: .white) }
        }
    }
}

// MARK: - Inputs

/// A labelled text box, like the desktop's forms: a small uppercase label,
/// then a dark box whose border lights up in the accent while typing.
struct InputField: View {
    let label: String
    @Binding var text: String
    var placeholder = ""
    var secure = false
    var contentType: UITextContentType? = nil
    var keyboard: UIKeyboardType = .default
    var submitLabel: SubmitLabel = .next
    var onSubmit: () -> Void = {}

    @Environment(ChatStore.self) private var store
    @FocusState private var focused: Bool

    var body: some View {
        let p = store.palette
        VStack(alignment: .leading, spacing: 6) {
            if !label.isEmpty { FieldLabel(label) }
            Group {
                if secure {
                    SecureField("", text: $text, prompt: Text(placeholder).foregroundColor(p.textMuted))
                } else {
                    TextField("", text: $text, prompt: Text(placeholder).foregroundColor(p.textMuted))
                }
            }
            .textContentType(contentType)
            .keyboardType(keyboard)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(submitLabel)
            .onSubmit(onSubmit)
            .focused($focused)
            .foregroundStyle(p.textStrong)
            .tint(p.accent)
            .padding(.horizontal, 12)
            .frame(height: 46)
            .background(p.bgDarkest, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? p.accent : p.border, lineWidth: 1))
            .animation(.easeOut(duration: 0.15), value: focused)
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
        }
    }
}

/// The desktop's small uppercase labels over fields and sections.
struct FieldLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    @Environment(ChatStore.self) private var store
    var body: some View {
        Text(text.uppercased())
            .font(.caption.weight(.heavy))
            .tracking(0.5)
            .foregroundStyle(store.palette.textMuted)
    }
}

/// A switch with its label, as a row.
struct ToggleRow: View {
    let label: String
    @Binding var isOn: Bool
    var detail: String? = nil
    @Environment(ChatStore.self) private var store

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.body)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(store.palette.textMuted)
                }
            }
        }
        .toggleStyle(.chriscord)
    }
}

/// Muted help text under a form.
struct FieldNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    @Environment(ChatStore.self) private var store
    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(store.palette.textMuted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// An error, in the desktop's red.
struct ErrorBox: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Icon("error", size: 18)
            Text(text).font(.footnote).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Color.ccRedLight)
        .padding(12)
        .background(Color.ccRed.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        .transition(.opacity)
    }
}

/// A search box (the desktop emoji picker's): magnifier, words, ✕ to clear.
struct SearchField: View {
    @Binding var text: String
    var prompt: String
    @Environment(ChatStore.self) private var store
    @FocusState private var focused: Bool

    var body: some View {
        let p = store.palette
        HStack(spacing: 8) {
            Icon("search", size: 18).foregroundStyle(p.textMuted)
            TextField("", text: $text, prompt: Text(prompt).foregroundColor(p.textMuted))
                .focused($focused)
                .foregroundStyle(p.text)
                .tint(p.accent)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !text.isEmpty {
                Button { text = "" } label: { Icon("cancel", size: 18).foregroundStyle(p.textMuted) }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
        .background(p.bgDark, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? p.accent : p.border, lineWidth: 1))
        .animation(.easeOut(duration: 0.15), value: focused)
    }
}

// MARK: - Tabs

/// Tabs in a pill (in place of iOS's segmented control): the chosen one
/// slides between them.
struct ChriscordTabs: View {
    struct Tab: Identifiable {
        let id: Int
        let label: String
        let icon: String
    }
    @Binding var selection: Int
    let tabs: [Tab]
    @Environment(ChatStore.self) private var store
    @Namespace private var ns

    var body: some View {
        let p = store.palette
        HStack(spacing: 2) {
            ForEach(tabs) { tab in
                let on = tab.id == selection
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { selection = tab.id }
                } label: {
                    HStack(spacing: 6) {
                        Icon(tab.icon, size: 18)
                        Text(tab.label).lineLimit(1)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(on ? p.textStrong : p.textMuted)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background {
                        if on {
                            RoundedRectangle(cornerRadius: 7)
                                .fill(p.bgLight)
                                .matchedGeometryEffect(id: "tab", in: ns)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(p.bgDark, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(p.border, lineWidth: 1))
    }
}

// MARK: - Screens and empty states

/// A screen's top bar, Chriscord's way: round buttons either side and a
/// title (in place of iOS's navigation bar).
struct ScreenHeader<Leading: View, Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing
    @Environment(ChatStore.self) private var store

    var body: some View {
        HStack(spacing: 12) {
            leading()
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.title3.weight(.heavy))
                    .foregroundStyle(store.palette.textStrong)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(store.palette.textMuted).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
    }
}

/// Nothing to show yet: an icon, a line, and what to do about it.
struct EmptyState<Actions: View>: View {
    let icon: String
    let title: String
    var text: String? = nil
    @ViewBuilder var actions: () -> Actions
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        VStack(spacing: 12) {
            Icon(icon, size: 44)
                .foregroundStyle(p.accent)
                .frame(width: 84, height: 84)
                .background(p.bgMid, in: Circle())
            Text(title)
                .font(.headline)
                .foregroundStyle(p.textStrong)
                .multilineTextAlignment(.center)
            if let text {
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(p.textMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            actions()
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 28)
        .frame(maxWidth: .infinity)
    }
}

extension EmptyState where Actions == EmptyView {
    init(icon: String, title: String, text: String? = nil) {
        self.init(icon: icon, title: title, text: text) { EmptyView() }
    }
}

// MARK: - Modal

/// One choice in a Chriscord modal.
struct ModalAction {
    var label: String
    var kind: ChriscordButtonStyle.Kind = .primary
    var run: () -> Void
}

extension View {
    /// The desktop's modal (in place of iOS's alerts and action sheets): a
    /// dimmed screen, a card with a title, a line of explanation, and its
    /// buttons, with Cancel. Put it on a full-screen view.
    func chriscordModal(isPresented: Binding<Bool>, title: String, message: String? = nil,
                        actions: [ModalAction]) -> some View {
        overlay {
            ChriscordModal(isPresented: isPresented, title: title, message: message, actions: actions)
        }
    }

    /// A yes/no question; destructive makes the button red.
    func chriscordConfirm(isPresented: Binding<Bool>, title: String, message: String? = nil,
                          confirm: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        chriscordModal(isPresented: isPresented, title: title, message: message,
                       actions: [ModalAction(label: confirm, kind: destructive ? .danger : .primary, run: action)])
    }
}

private struct ChriscordModal: View {
    @Binding var isPresented: Bool
    let title: String
    let message: String?
    let actions: [ModalAction]
    @Environment(ChatStore.self) private var store

    var body: some View {
        let p = store.palette
        ZStack {
            if isPresented {
                Color.black.opacity(0.6)
                    .ignoresSafeArea()
                    .onTapGesture { close() }
                    .transition(.opacity)
                VStack(alignment: .leading, spacing: 12) {
                    Text(title)
                        .font(.title3.weight(.heavy))
                        .foregroundStyle(p.textStrong)
                        .fixedSize(horizontal: false, vertical: true)
                    if let message {
                        Text(message)
                            .font(.subheadline)
                            .foregroundStyle(p.textMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    VStack(spacing: 8) {
                        ForEach(Array(actions.enumerated()), id: \.offset) { _, a in
                            Button(a.label) {
                                close()
                                a.run()
                            }
                            .buttonStyle(.chriscord(a.kind, large: true, fill: true))
                        }
                        Button("Cancel") { close() }
                            .buttonStyle(.chriscord(.ghost, large: true, fill: true))
                    }
                    .padding(.top, 8)
                }
                .padding(22)
                .frame(maxWidth: 420)
                .background(p.bgDark, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(p.border, lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 24, y: 8)
                .padding(24)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: isPresented)
    }

    private func close() { isPresented = false }
}
