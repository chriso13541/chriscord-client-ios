import SwiftUI

// Voice & Video settings (Account → Settings → Voice & Video), like the desktop's page.
// The microphone half is also in the menu you get holding your own tile in
// a call: the same settings, so changing one changes the other.

/// Your microphone: input volume, input sensitivity (with its meter) and
/// noise suppression.
struct MicSettings: View {
    /// Offer "Test microphone" (when not in a call; in one, the meter
    /// already moves).
    var offerTest = true
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let p = store.palette
        VStack(alignment: .leading, spacing: 14) {
            // Input volume.
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    FieldLabel("Input volume")
                    Spacer()
                    Text("\(Int((call.inputGain * 100).rounded()))%")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(call.inputGain == 1 ? p.textMuted : p.textStrong)
                }
                HStack(spacing: 10) {
                    Icon("mic_off", size: 18).foregroundStyle(p.textMuted)
                    Slider(value: Binding(get: { call.inputGain },
                                          set: { call.setInputGain(($0 * 100).rounded() / 100) }),
                           in: 0...2)
                        .tint(p.accent)
                    Icon("mic", size: 18).foregroundStyle(p.textMuted)
                }
                if call.inputGain != 1 {
                    Button("Reset to 100%") { call.setInputGain(1) }
                        .buttonStyle(.chriscord(.link))
                }
            }
            Rectangle().fill(p.border).frame(height: 1)

            // Input sensitivity.
            VStack(alignment: .leading, spacing: 10) {
                FieldLabel("Input sensitivity")
                ToggleRow(label: "Automatically determine input sensitivity",
                          isOn: Binding(get: { call.autoSensitivity }, set: { call.setSensitivity(auto: $0) }))
                SensitivityMeter()
                Text(readout)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(p.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if offerTest && !call.inCall {
                    Button {
                        if call.micTesting { call.stopMicTest() } else { call.startMicTest() }
                    } label: {
                        IconLabel(call.micTesting ? "Stop testing" : "Test microphone",
                                  icon: call.micTesting ? "stop" : "mic")
                    }
                    .buttonStyle(.chriscord(call.micTesting ? .danger : .ghost, large: true, fill: true))
                    FieldNote("Talk and you’ll hear yourself, with your volume, sensitivity and noise suppression applied: exactly what others would hear. Headphones stop it echoing.")
                }
            }
            Rectangle().fill(p.border).frame(height: 1)

            // Noise suppression.
            VStack(alignment: .leading, spacing: 6) {
                ToggleRow(label: "Noise suppression",
                          isOn: Binding(get: { call.noiseSuppression }, set: { call.setNoiseSuppression($0) }),
                          detail: "Takes background noise (fans, keyboards, hum, traffic) out of your microphone, so people only hear your voice. With it on, only a voice opens your microphone. It runs on this iPhone, before your voice is encrypted.")
                HStack(spacing: 4) {
                    Text("Powered by")
                    Text("RNNoise").fontWeight(.bold)
                }
                .font(.caption)
                .foregroundStyle(p.textMuted)
            }
        }
        .onDisappear { call.stopMicTest() }
    }

    private var readout: String {
        let call = store.call
        let live = call.inCall || call.micTesting
        let thr = call.autoSensitivity ? call.inputThreshold : call.sensitivityDB
        var s = call.autoSensitivity
            ? (live ? "Automatic: \(Int(thr.rounded())) dB, from your background noise" : "Automatic: set from your background noise once your microphone’s on")
            : "You need to be louder than \(Int(thr.rounded())) dB to be sent. Drag the marker to change it."
        if live {
            s += call.inputOpen ? " · you’re being sent" : " · \(Int(call.inputLevel.rounded())) dB now"
        }
        return s
    }
}

/// Your level against the sensitivity threshold: the bar turns green while
/// you're loud enough to be sent. With automatic sensitivity off, drag
/// anywhere on it to set the threshold.
struct SensitivityMeter: View {
    @Environment(ChatStore.self) private var store

    private static func x(_ db: Double, width: CGFloat) -> CGFloat {
        CGFloat((min(0, max(-100, db)) + 100) / 100) * width
    }

    var body: some View {
        let call = store.call
        let p = store.palette
        let manual = !call.autoSensitivity
        let thr = manual ? call.sensitivityDB : call.inputThreshold
        let live = call.inCall || call.micTesting
        GeometryReader { g in
            let w = g.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(p.bgLight)
                // Below the threshold: quiet; above it: sent.
                Capsule()
                    .fill(p.accent.opacity(0.18))
                    .padding(.leading, Self.x(thr, width: w))
                Capsule()
                    .fill(call.inputOpen ? Color.ccGreen : p.textMuted.opacity(0.6))
                    .frame(width: live ? max(6, Self.x(call.inputLevel, width: w)) : 0)
                    .animation(.linear(duration: 0.08), value: call.inputLevel)
                // The threshold.
                RoundedRectangle(cornerRadius: 2)
                    .fill(manual ? p.textStrong : p.textMuted)
                    .frame(width: 4, height: 26)
                    .offset(x: Self.x(thr, width: w) - 2)
                    .opacity(manual || live ? 1 : 0.4)
            }
            .frame(height: 14)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard manual else { return }
                        let db = Double(min(max(v.location.x / max(w, 1), 0), 1)) * 100 - 100
                        call.setSensitivity(db: db.rounded())
                    }
            )
        }
        .frame(height: 30)
        .accessibilityElement()
        .accessibilityLabel("Input sensitivity")
        .accessibilityValue("\(Int(thr.rounded())) decibels\(call.autoSensitivity ? ", automatic" : "")")
        .accessibilityAdjustableAction { dir in
            guard manual else { return }
            call.setSensitivity(db: call.sensitivityDB + (dir == .increment ? 2 : -2))
        }
    }
}

/// Account → Settings → Voice & Video.
struct VoiceSettingsPage: View {
    @Environment(ChatStore.self) private var store

    var body: some View {
        let call = store.call
        let p = store.palette
        VStack(alignment: .leading, spacing: 16) {
            section("Microphone") { MicSettings() }
            section("Output") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        FieldLabel("Output volume")
                        Spacer()
                        Text("\(Int((call.outputVolume * 100).rounded()))%")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(call.outputVolume == 1 ? p.textMuted : p.textStrong)
                    }
                    HStack(spacing: 10) {
                        Icon("volume_off", size: 18).foregroundStyle(p.textMuted)
                        Slider(value: Binding(get: { call.outputVolume },
                                              set: { call.setOutputVolume(($0 * 100).rounded() / 100) }),
                               in: 0...2)
                            .tint(p.accent)
                        Icon("volume_up", size: 18).foregroundStyle(p.textMuted)
                    }
                    if call.outputVolume != 1 {
                        Button("Reset to 100%") { call.setOutputVolume(1) }
                            .buttonStyle(.chriscord(.link))
                    }
                    FieldNote("Everyone in your calls, and streams you watch, on top of each person’s own volume. Echo cancellation is always on, so your speaker doesn’t come back through your microphone.")
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        let p = store.palette
        return VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).foregroundStyle(p.textStrong)
            content()
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(p.bgMid, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
