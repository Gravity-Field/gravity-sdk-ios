import SwiftUI
import UIKit

struct GravityFormTextInput: View {
    let element: Element
    let input: FormInput
    @ObservedObject var session: FormSession
    private var count: Int { session.state[input.attributeName]?.stringValue?.count ?? 0 }
    private var counter: String? { input.maxLength.flatMap { input.showCounter ? "\(count) / \($0)" : nil } }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                NativeFormTextInput(
                    input: input, style: element.style, session: session,
                    description: [counter, input.minimumHint].compactMap { $0 }.joined(separator: ", "))
                if (session.state[input.attributeName]?.stringValue ?? "").isEmpty {
                    Text(input.placeholder ?? "")
                        .foregroundColor(.secondary)
                        .padding(.top, element.style.padding?.top ?? 8)
                        .padding(.leading, (element.style.padding?.left ?? 8) + 5)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .frame(
                width: element.style.size.flatMap { $0.width }.map { CGFloat($0) },
                height: CGFloat(element.style.size.flatMap { $0.height } ?? 112))
            if let counter { Text(counter).font(.caption).accessibilityHidden(true) }
            if let hint = input.minimumHint { Text(hint).font(.caption).accessibilityHidden(true) }
        }
        .padding(
            EdgeInsets(
                top: element.style.margin?.top ?? 0, leading: element.style.margin?.left ?? 0,
                bottom: element.style.margin?.bottom ?? 0, trailing: element.style.margin?.right ?? 0))
    }
}

struct NativeFormTextInput: UIViewRepresentable {
    let input: FormInput
    let style: Style
    let session: FormSession
    let description: String
    func makeUIView(context: Context) -> GravityFormTextView {
        let view = GravityFormTextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "gravity.form.\(input.attributeName)"
        return view
    }
    func updateUIView(_ view: GravityFormTextView, context: Context) {
        context.coordinator.parent = self
        let text = session.state[input.attributeName]?.stringValue ?? ""
        if view.text != text { view.text = text }
        view.isEditable = !session.isSubmitting && !session.isFinished
        view.isSelectable = view.isEditable
        view.accessibilityLabel = input.placeholder ?? ""
        view.accessibilityHint = description
        let pointSize = style.textStyle?.fontSize ?? style.fontSize ?? Double(UIFont.labelFontSize)
        let weight = (style.textStyle?.fontWeight ?? style.fontWeight)?.toUIFontWeight()
        let base: UIFont
        if let custom = GravitySDK.instance.customFont {
            if let weight {
                // A fixed face/name (for example Menlo-Regular) wins over a
                // weight trait. Match within its family while retaining other
                // custom descriptor attributes such as italic traits/features.
                var attributes = custom.fontDescriptor.fontAttributes
                attributes.removeValue(forKey: .name)
                attributes.removeValue(forKey: .face)
                attributes[.family] = custom.familyName
                var traits = attributes[.traits] as? [UIFontDescriptor.TraitKey: Any] ?? [:]
                traits[.symbolic] = custom.fontDescriptor.symbolicTraits.subtracting(.traitBold).rawValue
                traits[.weight] = weight.rawValue
                attributes[.traits] = traits
                base = UIFont(descriptor: UIFontDescriptor(fontAttributes: attributes), size: pointSize)
            } else {
                base = custom.withSize(pointSize)
            }
        } else {
            base = UIFont.systemFont(ofSize: pointSize, weight: weight ?? .regular)
        }
        let font = UIFontMetrics.default.scaledFont(for: base)
        if view.font != font { view.font = font }
        view.adjustsFontForContentSizeCategory = true
        view.textColor = (style.textStyle?.color ?? style.textColor).map(UIColor.init) ?? .label
        view.backgroundColor = style.backgroundColor.map(UIColor.init) ?? .secondarySystemBackground
        view.layer.cornerRadius = style.cornerRadius ?? 0
        let inset = UIEdgeInsets(
            top: style.padding?.top ?? 8, left: style.padding?.left ?? 8,
            bottom: style.padding?.bottom ?? 8, right: style.padding?.right ?? 8)
        if view.textContainerInset != inset { view.textContainerInset = inset }
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: NativeFormTextInput
        init(_ parent: NativeFormTextInput) { self.parent = parent }
        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard !parent.session.isSubmitting, !parent.session.isFinished,
                let range = Range(range, in: textView.text ?? "")
            else { return false }
            let next = (textView.text ?? "").replacingCharacters(in: range, with: text)
            let limited = parent.input.limited(next)
            if next != limited {
                textView.text = limited
                parent.session.setValue(.string(limited), for: parent.input.attributeName)
                return false
            }
            return true
        }
        func textViewDidChange(_ textView: UITextView) {
            parent.session.setValue(.string(parent.input.limited(textView.text)), for: parent.input.attributeName)
        }
        func textViewDidBeginEditing(_ textView: UITextView) { (textView as? GravityFormTextView)?.revealInForm() }
    }
}

final class GravityFormTextView: UITextView {
    private var keyboardObserver: NSObjectProtocol?
    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        keyboardObserver = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardDidChangeFrameNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.isFirstResponder else { return }
            self.revealInForm()
        }
    }
    required init?(coder: NSCoder) { super.init(coder: coder) }
    deinit { if let keyboardObserver { NotificationCenter.default.removeObserver(keyboardObserver) } }

    override var keyCommands: [UIKeyCommand]? {
        [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(hideKeyboard))]
    }
    @objc private func hideKeyboard() { resignFirstResponder() }
    func revealInForm() {
        var ancestor = superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView {
                scroll.scrollRectToVisible(convert(bounds, to: scroll).insetBy(dx: 0, dy: -12), animated: false)
            }
            ancestor = view.superview
        }
    }
}

struct GravityFormRating: View {
    let element: Element
    let input: FormInput
    @ObservedObject var session: FormSession
    let submit: (OnClickModel) -> Void
    private var selected: Int { session.state[input.attributeName]?.intValue ?? 0 }
    var body: some View {
        HStack(spacing: element.ratingStyle.itemSpacing) {
            ForEach(1...5, id: \.self) { n in
                Button {
                    guard !session.isSubmitting, !session.isFinished else { return }
                    session.setValue(.integer(Int64(n)), for: input.attributeName)
                    if let action = input.options?[n - 1].onClick { submit(action) }
                } label: {
                    Image(systemName: n <= selected ? "star.fill" : "star")
                        .resizable().aspectRatio(contentMode: .fit)
                        .frame(width: element.ratingStyle.itemSize, height: element.ratingStyle.itemSize)
                        .foregroundColor(
                            n <= selected ? element.ratingStyle.selectedColor : element.ratingStyle.unselectedColor)
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("Оценка \(n) из 5")
                .accessibilityAddTraits(n == selected ? .isSelected : [])
                .accessibilityIdentifier("gravity.form.\(input.attributeName).\(n)")
                .disabled(session.isSubmitting || session.isFinished)
            }
        }
        .padding(
            EdgeInsets(
                top: element.style.margin?.top ?? 0, leading: element.style.margin?.left ?? 0,
                bottom: element.style.margin?.bottom ?? 0, trailing: element.style.margin?.right ?? 0))
    }
}

internal struct FormRatingStyle: Decodable {
    var itemSize: Double = 36
    var itemSpacing: Double = 8
    var selectedColor: Color = Color(red: 245.0 / 255, green: 166.0 / 255, blue: 35.0 / 255)
    var unselectedColor: Color = Color(red: 217.0 / 255, green: 217.0 / 255, blue: 217.0 / 255)
    init() {}
    private enum Keys: String, CodingKey { case itemSize, itemSpacing, selectedColor, unselectedColor }
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: Keys.self)
        if let size = try? c.decodeOptionalDimension(forKey: .itemSize), size.isFinite, size > 0 { itemSize = size }
        if let spacing = try? c.decodeOptionalDimension(forKey: .itemSpacing), spacing.isFinite, spacing >= 0 {
            itemSpacing = spacing
        }
        selectedColor = c.decodeOptionalColor(forKey: .selectedColor) ?? selectedColor
        unselectedColor = c.decodeOptionalColor(forKey: .unselectedColor) ?? unselectedColor
    }
}
internal struct FormStyleProjection: Decodable { let rating: FormRatingStyle? }
