import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The message box. A UIKit text view underneath, because SwiftUI's
/// TextField only ever offers Paste for text: this one also takes pasted
/// pictures (a copied screenshot, an image from Safari or Photos) and hands
/// them to onPasteImages to attach. Grows with what you type, up to
/// maxLines, then scrolls.
struct ComposerTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    var placeholder: String
    var textColor: Color
    var placeholderColor: Color
    var tint: Color
    var maxLines = 6
    /// False while something's over the chat (the drawer, the call screen):
    /// the box gives up the keyboard and can't take it then. (iOS gave focus
    /// back to it as the channel list finished sliding in, bringing the
    /// keyboard back up after the swipe had put it away.)
    var canFocus = true
    /// Where the caret is (UTF-16 offset), as it moves: for @mention suggestions.
    var onCaret: ((Int) -> Void)? = nil
    /// Put the caret here (UTF-16 offset) once the text's been set; reset to nil after.
    var caretRequest: Binding<Int?>? = nil
    var onPasteImages: ([PastedImage]) -> Void

    func makeUIView(context: Context) -> PasteTextView {
        let v = PasteTextView()
        v.delegate = context.coordinator
        v.backgroundColor = .clear
        v.font = UIFont.preferredFont(forTextStyle: .body)
        v.adjustsFontForContentSizeCategory = true
        v.textContainerInset = .zero
        v.textContainer.lineFragmentPadding = 0
        v.isScrollEnabled = false
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.placeholderLabel.font = v.font
        v.placeholderLabel.adjustsFontForContentSizeCategory = true
        v.placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        v.addSubview(v.placeholderLabel)
        NSLayoutConstraint.activate([
            v.placeholderLabel.leadingAnchor.constraint(equalTo: v.leadingAnchor),
            v.placeholderLabel.topAnchor.constraint(equalTo: v.topAnchor),
            v.placeholderLabel.widthAnchor.constraint(equalTo: v.widthAnchor),
        ])
        return v
    }

    func updateUIView(_ v: PasteTextView, context: Context) {
        context.coordinator.parent = self
        if v.text != text { v.text = text }
        if let req = caretRequest?.wrappedValue {
            let len = (v.text as NSString).length
            v.selectedRange = NSRange(location: min(max(0, req), len), length: 0)
            let binding = caretRequest
            DispatchQueue.main.async { binding?.wrappedValue = nil }
        }
        v.textColor = UIColor(textColor)
        v.tintColor = UIColor(tint)
        v.placeholderLabel.text = placeholder
        v.placeholderLabel.textColor = UIColor(placeholderColor)
        v.placeholderLabel.isHidden = !text.isEmpty
        v.onPasteImages = onPasteImages
        v.canFocus = canFocus
        if !canFocus, v.isFirstResponder {
            DispatchQueue.main.async { v.resignFirstResponder() }
        }
        // Focus asked for from outside (replying, say), and dropped. Only
        // when it changes: acting on the value itself grabbed the keyboard
        // back whenever an update landed before the binding caught up
        // (swiping to the drawer left it up).
        let was = context.coordinator.lastFocused
        context.coordinator.lastFocused = focused
        if focused, !was, !v.isFirstResponder, v.window != nil {
            DispatchQueue.main.async { v.becomeFirstResponder() }
        } else if !focused, was, v.isFirstResponder {
            DispatchQueue.main.async { v.resignFirstResponder() }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView v: PasteTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 240
        let fit = v.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let line = (v.font ?? .preferredFont(forTextStyle: .body)).lineHeight
        let maxHeight = ceil(line * CGFloat(maxLines))
        let scrolls = fit.height > maxHeight
        if v.isScrollEnabled != scrolls { DispatchQueue.main.async { v.isScrollEnabled = scrolls } }
        return CGSize(width: width, height: max(ceil(line), min(fit.height, maxHeight)))
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposerTextView
        var lastFocused = false
        init(parent: ComposerTextView) { self.parent = parent }

        func textViewDidChange(_ v: UITextView) {
            parent.text = v.text
            parent.onCaret?(v.selectedRange.location)
            (v as? PasteTextView)?.placeholderLabel.isHidden = !v.text.isEmpty
        }
        func textViewDidChangeSelection(_ v: UITextView) {
            // Also when the text's set from outside, mid-update: after it.
            let at = v.selectedRange.location, report = parent.onCaret
            DispatchQueue.main.async { report?(at) }
        }
        func textViewDidBeginEditing(_ v: UITextView) {
            lastFocused = true
            if !parent.focused { parent.focused = true }
        }
        func textViewDidEndEditing(_ v: UITextView) {
            lastFocused = false
            if parent.focused { parent.focused = false }
        }
    }

    final class PasteTextView: UITextView {
        var onPasteImages: (([PastedImage]) -> Void)?
        let placeholderLabel = UILabel()
        var canFocus = true

        override var canBecomeFirstResponder: Bool { canFocus && super.canBecomeFirstResponder }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)), UIPasteboard.general.hasImages { return true }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_ sender: Any?) {
            let images = PastedImage.fromPasteboard()
            if !images.isEmpty, let onPasteImages {
                onPasteImages(images)
                return
            }
            super.paste(sender)
        }
    }
}

/// A picture from the clipboard, in the format it was copied in where
/// that's one other apps show (GIFs stay moving), else as a PNG.
struct PastedImage {
    var data: Data
    var ext: String

    static func fromPasteboard() -> [PastedImage] {
        let pb = UIPasteboard.general
        guard pb.hasImages else { return [] }
        let kept: [(UTType, String)] = [(.gif, "gif"), (.png, "png"), (.jpeg, "jpg"), (.webP, "webp")]
        var out: [PastedImage] = []
        for item in pb.items {
            var found: PastedImage?
            for (type, ext) in kept {
                if let d = item[type.identifier] as? Data { found = PastedImage(data: d, ext: ext); break }
                if let img = item[type.identifier] as? UIImage, let d = img.pngData() { found = PastedImage(data: d, ext: "png"); break }
            }
            if found == nil {
                // Anything else that's a picture (HEIC, TIFF…): as a PNG.
                for (key, value) in item where UTType(key)?.conforms(to: .image) == true {
                    let img = (value as? UIImage) ?? (value as? Data).flatMap(UIImage.init(data:))
                    if let d = img?.pngData() { found = PastedImage(data: d, ext: "png"); break }
                }
            }
            if let found { out.append(found) }
        }
        if out.isEmpty, let img = pb.image, let d = img.pngData() { out.append(PastedImage(data: d, ext: "png")) }
        return out
    }
}
