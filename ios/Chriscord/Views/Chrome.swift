import SwiftUI
import UIKit

/// Chriscord's own round buttons (back, search, close…), in the theme's
/// colours, instead of iOS's glass toolbar buttons.
struct CircleButton: View {
    let icon: String
    var label: String = ""
    var size: CGFloat = 36
    let action: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(store.palette.text)
                .frame(width: size, height: size)
                .background(store.palette.bgMid, in: Circle())
                .overlay(Circle().strokeBorder(store.palette.border, lineWidth: 1))
        }
        .buttonStyle(ChromePressStyle())
        .accessibilityLabel(label.isEmpty ? icon : label)
    }
}

struct ChromePressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// Reaches the UIScrollView a SwiftUI ScrollView is built on, to set what
/// SwiftUI doesn't offer. Put it in the scroll view's content as a background.
struct ScrollViewTweak: UIViewRepresentable {
    let tweak: (UIScrollView) -> Void

    func makeUIView(context: Context) -> Finder {
        let v = Finder()
        v.tweak = tweak
        v.isUserInteractionEnabled = false
        return v
    }
    func updateUIView(_ v: Finder, context: Context) { v.tweak = tweak; v.apply() }

    final class Finder: UIView {
        var tweak: ((UIScrollView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }
        func apply() {
            DispatchQueue.main.async { [weak self] in
                var v = self?.superview
                while let view = v, !(view is UIScrollView) { v = view.superview }
                if let sv = v as? UIScrollView { self?.tweak?(sv) }
            }
        }
    }
}

/// A sheet's top bar: a title and a round ✕.
struct SheetHeader: View {
    let title: String
    var subtitle: String? = nil
    let close: () -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.headline).foregroundStyle(store.palette.textStrong).lineLimit(1)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(store.palette.textMuted).lineLimit(1)
                }
            }
            Spacer()
            CircleButton(icon: "xmark", label: "Close", size: 32, action: close)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }
}

/// With the system bar hidden (the chat uses its own header), iOS stops
/// the swipe-from-the-left-edge "back" gesture. This turns it back on for
/// every pushed screen.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }
}
