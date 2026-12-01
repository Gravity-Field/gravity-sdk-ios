import SwiftUI
import UIKit

private let linkColor = Color(red: 0x69 / 255, green: 0x41 / 255, blue: 0xC6 / 255)
private let linkUIColor = UIColor(red: 0x69 / 255, green: 0x41 / 255, blue: 0xC6 / 255, alpha: 1)

/// Assistant answer text. Links open outside the app without closing the chat.
internal struct AssistantRichText: View {
    let blocks: [AssistantTextBlock]
    let fontSize: CGFloat
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case let .paragraph(spans):
                    spansText(spans)

                case let .bulletList(items):
                    listItems(items.map { (marker: "•", spans: $0) })

                case let .orderedList(start, delimiter, items):
                    listItems(items.enumerated().map { index, spans in
                        (marker: "\(start + index)\(delimiter)", spans: spans)
                    })
                }
            }
        }
    }

    private func listItems(_ items: [(marker: String, spans: [AssistantTextSpan])]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.marker)
                        .font(.system(size: fontSize))
                        .foregroundColor(color)
                    spansText(item.spans)
                }
            }
        }
    }

    private func spansText(_ spans: [AssistantTextSpan]) -> some View {
        AssistantSpansText(spans: spans, fontSize: fontSize, color: color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct AssistantSpansText: View {
    let spans: [AssistantTextSpan]
    let fontSize: CGFloat
    let color: Color

    var body: some View {
        Group {
            if #available(iOS 15.0, *) {
                Text(attributed())
                    .tint(linkColor)
                    .font(.system(size: fontSize))
                    .foregroundColor(color)
            } else if spans.contains(where: { $0.url != nil }) {
                AssistantLinkText(text: linkedText())
            } else {
                spans.reduce(Text(verbatim: "")) { text, span in text + Text(verbatim: span.text).font(font(span)) }
                    .font(.system(size: fontSize))
                    .foregroundColor(color)
            }
        }
    }

    @available(iOS 15.0, *)
    private func attributed() -> AttributedString {
        var result = AttributedString()
        for span in spans {
            var part = AttributedString(span.text)
            part.font = font(span)
            if let url = span.url.flatMap(URL.init(string:)) {
                part.link = url
                part.underlineStyle = .single
            }
            result += part
        }
        return result
    }

    private func linkedText() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let textColor = UIColor(color)
        for span in spans {
            var attributes: [NSAttributedString.Key: Any] = [.font: uiFont(span), .foregroundColor: textColor]
            if let url = span.url.flatMap(URL.init(string:)) { attributes[.link] = url }
            result.append(NSAttributedString(string: span.text, attributes: attributes))
        }
        return result
    }

    private func font(_ span: AssistantTextSpan) -> Font {
        var font = Font.system(size: fontSize)
        if span.bold { font = font.bold() }
        if span.italic { font = font.italic() }
        return font
    }

    private func uiFont(_ span: AssistantTextSpan) -> UIFont {
        let base = UIFont.systemFont(ofSize: fontSize)
        var traits: UIFontDescriptor.SymbolicTraits = []
        if span.bold { traits.insert(.traitBold) }
        if span.italic { traits.insert(.traitItalic) }
        guard !traits.isEmpty, let descriptor = base.fontDescriptor.withSymbolicTraits(traits) else { return base }
        return UIFont(descriptor: descriptor, size: fontSize)
    }
}

/// Text with tappable links for iOS 14, where SwiftUI `Text` cannot open links.
private struct AssistantLinkText: UIViewRepresentable {
    let text: NSAttributedString

    func makeUIView(context: Context) -> LinkTextView {
        LinkTextView()
    }

    func updateUIView(_ view: LinkTextView, context: Context) {
        guard view.attributedText != text else { return }
        view.attributedText = text
        view.invalidateIntrinsicContentSize()
    }
}

/// Read-only text view sized to its content. Only touches on links are handled,
/// so the text cannot be selected and other touches reach the views behind it.
private final class LinkTextView: UITextView {

    private var measuredWidth: CGFloat = 0

    init() {
        super.init(frame: .zero, textContainer: nil)
        isEditable = false
        isScrollEnabled = false
        isSelectable = true
        dataDetectorTypes = []
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        linkTextAttributes = [
            .foregroundColor: linkUIColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 0 ? bounds.width : UIView.layoutFittingExpandedSize.width
        let fitting = sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: UIView.noIntrinsicMetric, height: ceil(fitting.height))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width != measuredWidth else { return }
        measuredWidth = bounds.width
        invalidateIntrinsicContentSize()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event), textStorage.length > 0 else { return false }
        let location = CGPoint(x: point.x - textContainerInset.left, y: point.y - textContainerInset.top)
        let glyph = layoutManager.glyphIndex(for: location, in: textContainer)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard glyphRect.contains(location) else { return false }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        return index < textStorage.length && textStorage.attribute(.link, at: index, effectiveRange: nil) != nil
    }
}
