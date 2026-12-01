import Foundation

/// Text format of assistant answers; anything except `markdown` is plain text.
internal enum AssistantMessageFormat: Equatable {
    case plainText
    case markdown

    init(_ raw: String?) {
        self = raw == "markdown" ? .markdown : .plainText
    }
}

/// Run of text with one style; `url` is set for a clickable HTTP(S) link.
internal struct AssistantTextSpan: Equatable {
    var text: String
    var bold = false
    var italic = false
    var url: String?
}

internal enum AssistantTextBlock: Equatable {
    case paragraph([AssistantTextSpan])
    case bulletList([[AssistantTextSpan]])
    case orderedList(start: Int, delimiter: Character, items: [[AssistantTextSpan]])
}

/// Parses assistant answers. Markdown supports paragraphs, line breaks, bold, italic,
/// bullet and ordered lists and backslash escapes; headings, tables, link syntax and HTML
/// stay plain text. Absolute HTTP(S) URLs are clickable in both formats.
internal enum AssistantMarkdown {

    private static let bulletItem = try! NSRegularExpression(pattern: #"^ {0,3}[-*+][ \t]+(.*)$"#)
    private static let orderedItem = try! NSRegularExpression(pattern: #"^ {0,3}([0-9]{1,9})([.)])[ \t]+(.*)$"#)

    private static let asciiPunctuation = Set("!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~")
    private static let urlTrailingPunctuation = Set(".,:;!?*_'")
    private static let urlStoppers = Set("<>\"")
    private static let authorityEnd = Set("/?#")

    static func parse(_ text: String, format: AssistantMessageFormat) -> [AssistantTextBlock] {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        switch format {
        case .plainText: return [.paragraph(linkify(normalized))]
        case .markdown: return parseBlocks(normalized)
        }
    }

    /// Text for the clipboard: no markup, `•` for bullets, list numbering kept, blank line between blocks.
    static func plainText(_ blocks: [AssistantTextBlock]) -> String {
        blocks.map { block in
            switch block {
            case let .paragraph(spans):
                return text(of: spans)
            case let .bulletList(items):
                return items.map { "• " + text(of: $0) }.joined(separator: "\n")
            case let .orderedList(start, delimiter, items):
                return items.enumerated()
                    .map { "\(start + $0.offset)\(delimiter) " + text(of: $0.element) }
                    .joined(separator: "\n")
            }
        }.joined(separator: "\n\n")
    }

    private static func text(of spans: [AssistantTextSpan]) -> String {
        spans.map(\.text).joined()
    }

    private static func parseBlocks(_ text: String) -> [AssistantTextBlock] {
        var blocks: [AssistantTextBlock] = []
        var paragraph: [String] = []
        var listItems: [String] = []
        var orderedStart: Int?
        var orderedDelimiter: Character?

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(parseInline(paragraph.joined(separator: "\n"))))
            paragraph.removeAll()
        }

        func flushList() {
            guard !listItems.isEmpty else { return }
            let items = listItems.map(parseInline)
            if let start = orderedStart, let delimiter = orderedDelimiter {
                blocks.append(.orderedList(start: start, delimiter: delimiter, items: items))
            } else {
                blocks.append(.bulletList(items))
            }
            listItems.removeAll()
            orderedStart = nil
            orderedDelimiter = nil
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.nonBlank == nil {
                flushParagraph()
                flushList()
                continue
            }

            if let groups = match(bulletItem, line) {
                flushParagraph()
                if orderedStart != nil { flushList() }
                listItems.append(trimEnd(groups[1]))
                continue
            }

            // As in CommonMark, only a list starting at 1 may interrupt a paragraph.
            if let groups = match(orderedItem, line), let number = Int(groups[1]),
               paragraph.isEmpty || number == 1 {
                flushParagraph()
                let delimiter = Character(groups[2])
                if orderedStart == nil || orderedDelimiter != delimiter {
                    flushList()
                    orderedStart = number
                    orderedDelimiter = delimiter
                }
                listItems.append(trimEnd(groups[3]))
                continue
            }

            flushList()
            paragraph.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        flushParagraph()
        flushList()
        return blocks
    }

    /// Capture groups of a whole-line match, starting with the whole line.
    private static func match(_ regex: NSRegularExpression, _ line: String) -> [String]? {
        let range = NSRange(line.startIndex..., in: line)
        guard let result = regex.firstMatch(in: line, range: range) else { return nil }
        return (0..<result.numberOfRanges).map { index in
            Range(result.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }
    }

    private static func trimEnd(_ text: String) -> String {
        var result = text
        while let last = result.last, last.isWhitespace { result.removeLast() }
        return result
    }

    private static func linkify(_ text: String) -> [AssistantTextSpan] {
        let chars = Array(text)
        var spans: [AssistantTextSpan] = []
        var position = 0
        for url in findUrls(chars) {
            if url.lowerBound > position {
                spans.append(AssistantTextSpan(text: String(chars[position..<url.lowerBound])))
            }
            let value = String(chars[url])
            spans.append(AssistantTextSpan(text: value, url: value))
            position = url.upperBound
        }
        if position < chars.count {
            spans.append(AssistantTextSpan(text: String(chars[position...])))
        }
        return spans
    }

    private static func parseInline(_ text: String) -> [AssistantTextSpan] {
        let chars = Array(text)
        let parser = InlineParser(text: chars, urls: findUrls(chars))
        parser.parse(0, chars.count, bold: false, italic: false)
        return parser.spans
    }

    /// Ranges of absolute HTTP(S) URLs, without trailing punctuation and unbalanced brackets.
    private static func findUrls(_ text: [Character]) -> [Range<Int>] {
        var urls: [Range<Int>] = []
        var from = 0
        while from < text.count {
            guard let (start, afterScheme) = findScheme(text, from: from) else { break }
            from = afterScheme
            if start > 0, isLetterOrDigit(text[start - 1]) { continue }

            var end = from
            while end < text.count, !text[end].isWhitespace, !urlStoppers.contains(text[end]) { end += 1 }
            end = trimUrlEnd(text, start: start, end: end)

            let authority = text[from..<max(from, end)].prefix { !authorityEnd.contains($0) }
            guard let first = authority.first, isLetterOrDigit(first) else { continue }

            urls.append(start..<end)
            from = end
        }
        return urls
    }

    /// Start and end of the next case-insensitive `http://` or `https://` from `from`.
    private static func findScheme(_ text: [Character], from: Int) -> (Int, Int)? {
        var index = from
        while index < text.count {
            if let end = schemeEnd(text, at: index) { return (index, end) }
            index += 1
        }
        return nil
    }

    private static func schemeEnd(_ text: [Character], at index: Int) -> Int? {
        var position = index
        for expected in "http" {
            guard position < text.count, text[position].lowercased() == String(expected) else { return nil }
            position += 1
        }
        if position < text.count, text[position].lowercased() == "s" { position += 1 }
        for expected in "://" {
            guard position < text.count, text[position] == expected else { return nil }
            position += 1
        }
        return position
    }

    private static func trimUrlEnd(_ text: [Character], start: Int, end: Int) -> Int {
        var last = end
        while last > start {
            let char = text[last - 1]
            let unbalanced: Bool
            switch char {
            case ")": unbalanced = count(text, start, last, "(") < count(text, start, last, ")")
            case "]": unbalanced = count(text, start, last, "[") < count(text, start, last, "]")
            default: unbalanced = false
            }
            if urlTrailingPunctuation.contains(char) || unbalanced { last -= 1 } else { break }
        }
        return last
    }

    private static func count(_ text: [Character], _ start: Int, _ end: Int, _ char: Character) -> Int {
        text[start..<end].filter { $0 == char }.count
    }

    fileprivate static func isLetterOrDigit(_ char: Character) -> Bool {
        char.isLetter || char.isNumber
    }

    fileprivate static func isEscapable(_ char: Character) -> Bool {
        asciiPunctuation.contains(char)
    }
}

private final class InlineParser {
    private let text: [Character]
    private let urls: [Range<Int>]
    private(set) var spans: [AssistantTextSpan] = []

    init(text: [Character], urls: [Range<Int>]) {
        self.text = text
        self.urls = urls
    }

    func parse(_ start: Int, _ end: Int, bold: Bool, italic: Bool) {
        var buffer = ""

        func flush() {
            guard !buffer.isEmpty else { return }
            append(AssistantTextSpan(text: buffer, bold: bold, italic: italic))
            buffer = ""
        }

        var index = start
        while index < end {
            if let url = urlAt(index), url.upperBound <= end {
                flush()
                let value = String(text[url])
                append(AssistantTextSpan(text: value, bold: bold, italic: italic, url: value))
                index = url.upperBound
                continue
            }

            let char = text[index]
            if isEscape(index, end) {
                buffer.append(text[index + 1])
                index += 2
                continue
            }

            if char == "*" || char == "_" {
                let run = runLength(index, end)
                if run <= 3, canOpen(index, run, end) {
                    let close = findCloser(index + run, end, char, run)
                    if close >= 0 {
                        flush()
                        parse(index + run, close, bold: bold || run >= 2, italic: italic || run != 2)
                        index = close + run
                        continue
                    }
                }
                buffer.append(contentsOf: text[index..<index + run])
                index += run
                continue
            }

            buffer.append(char)
            index += 1
        }

        flush()
    }

    private func append(_ span: AssistantTextSpan) {
        if let previous = spans.last, previous.url == nil, span.url == nil,
           previous.bold == span.bold, previous.italic == span.italic {
            spans[spans.count - 1].text += span.text
        } else {
            spans.append(span)
        }
    }

    private func urlAt(_ index: Int) -> Range<Int>? {
        urls.first { $0.lowerBound == index }
    }

    private func isEscape(_ index: Int, _ end: Int) -> Bool {
        text[index] == "\\" && index + 1 < end && AssistantMarkdown.isEscapable(text[index + 1])
    }

    private func runLength(_ index: Int, _ end: Int) -> Int {
        var length = 0
        while index + length < end, text[index + length] == text[index] { length += 1 }
        return length
    }

    /// Underscores inside words and article numbers never open emphasis.
    private func canOpen(_ index: Int, _ run: Int, _ end: Int) -> Bool {
        let next = index + run
        if next >= end || text[next].isWhitespace { return false }
        return text[index] != "_" || index == 0 || !AssistantMarkdown.isLetterOrDigit(text[index - 1])
    }

    /// Start of the closing marker; a longer run closes with its last characters, as in `**a *b***`.
    private func findCloser(_ from: Int, _ end: Int, _ char: Character, _ run: Int) -> Int {
        var index = from
        while index < end {
            if let url = urlAt(index) {
                index = url.upperBound
                continue
            }
            if isEscape(index, end) {
                index += 2
                continue
            }
            if text[index] != char {
                index += 1
                continue
            }

            let length = runLength(index, end)
            let after = index + length
            let closes = length >= run
                && index > from
                && !text[index - 1].isWhitespace
                && (char != "_" || after >= text.count || !AssistantMarkdown.isLetterOrDigit(text[after]))
            if closes { return after - run }
            index = after
        }
        return -1
    }
}
