import Foundation
import XCTest
@testable import GravitySDK

private func millis(_ date: Date?) -> Int64? {
    date.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
}

final class ShoppingDialogsTests: XCTestCase {

    func testPageKeepsCursorOnlyWhileMoreIsAvailable() throws {
        let page = try XCTUnwrap(ShoppingDialogsPage.fromJson(assistantJson(#"""
        {
          "items": [{
            "threadId": "thread-42",
            "title": "Подберите рюкзак",
            "createdAt": "2026-11-13T10:00:00Z",
            "lastMessageAt": "2026-11-13T10:01:00Z"
          }],
          "pagination": {"hasMore": true, "nextCursor": "opaque-cursor"}
        }
        """#)))

        XCTAssertEqual(page.items.map(\.threadId), ["thread-42"])
        XCTAssertEqual(page.items.map(\.title), ["Подберите рюкзак"])
        XCTAssertEqual(page.items.map { millis($0.updatedAt) }, [1_794_564_060_000])
        XCTAssertEqual(page.nextCursor, "opaque-cursor")

        let last = try XCTUnwrap(ShoppingDialogsPage.fromJson(assistantJson(
            #"{"items": [], "pagination": {"hasMore": false, "nextCursor": "stale"}}"#
        )))
        XCTAssertNil(last.nextCursor)
    }

    func testRowsWithoutThreadAreSkippedAndBlankTitleIsDropped() throws {
        let page = try XCTUnwrap(ShoppingDialogsPage.fromJson(assistantJson(#"""
        {
          "items": [
            {"title": "No thread"},
            {"threadId": " ", "title": "Blank thread"},
            {"threadId": "thread-1", "title": " ", "createdAt": "2026-11-13T10:00:00Z"}
          ]
        }
        """#)))

        XCTAssertEqual(page.items.map(\.threadId), ["thread-1"])
        XCTAssertEqual(page.items.map(\.title), [nil])
        XCTAssertEqual(page.items.map { millis($0.updatedAt) }, [1_794_564_000_000])
        XCTAssertNil(page.nextCursor)
    }

    func testMissingItemsBreakTheContract() {
        XCTAssertNil(ShoppingDialogsPage.fromJson(assistantJson(#"{"pagination": {"hasMore": false}}"#)))
    }

    func testIsoDateTimesAreParsed() {
        XCTAssertEqual(millis(parseIsoDate("2026-11-13T10:01:00Z")), 1_794_564_060_000)
        XCTAssertEqual(millis(parseIsoDate("2026-11-13T10:01:00.123456Z")), 1_794_564_060_123)
        XCTAssertEqual(millis(parseIsoDate("2026-11-13T15:01:00+05:00")), 1_794_564_060_000)
        XCTAssertEqual(millis(parseIsoDate("2026-11-13T10:01:00.5+0000")), 1_794_564_060_500)
        XCTAssertNil(parseIsoDate("2026-11-13"))
        XCTAssertNil(parseIsoDate("2026-13-45T10:01:00Z"))
        XCTAssertNil(parseIsoDate(nil))
    }
}

final class ShoppingHistoryTests: XCTestCase {

    private let answer = #"""
    {
      "id": "shopping:assistant:answer-1",
      "role": "assistant",
      "response": {
        "contents": [
          {"type": "message", "value": "Вот **рюкзаки**"},
          {"type": "products", "shelf_id": "shelf-1", "value": [{"name": "Рюкзак", "sku": "BAG-1"}]}
        ],
        "ui": {"suggests": ["Покажите варианты"]}
      },
      "feedback": {"reaction": "like"}
    }
    """#

    private func questions(_ history: ShoppingHistory) -> [String] {
        history.items.compactMap {
            if case let .question(id, text) = $0 { return "\(id ?? "nil"): \(text)" }
            return nil
        }
    }

    func testAnswersUseTopLevelFormatAndKeepTheirId() throws {
        let history = try XCTUnwrap(ShoppingHistory.fromJson(assistantJson(#"{"messageFormat": "markdown", "items": [\#(answer)]}"#)))

        XCTAssertEqual(history.items.count, 1)
        guard case let .answer(response, reaction)? = history.items.first else {
            return XCTFail("Expected an answer, got \(history.items)")
        }
        XCTAssertEqual(response.assistantMessageId, "shopping:assistant:answer-1")
        XCTAssertEqual(response.messageFormat, .markdown)
        XCTAssertEqual(response.contents.count, 2)
        XCTAssertEqual(response.suggests, ["Покажите варианты"])
        XCTAssertEqual(reaction, "like")
    }

    func testQuestionTextComesFromStringOrTextParts() throws {
        let history = try XCTUnwrap(ShoppingHistory.fromJson(assistantJson(#"""
        {
          "items": [
            {"id": "q-1", "role": "user", "content": "Нужен рюкзак"},
            {"role": "user", "content": [
              "Для города",
              {"type": "text", "text": "до 3000"},
              {"type": "image", "text": "skipped"}
            ]}
          ]
        }
        """#)))

        XCTAssertEqual(history.items.count, 2)
        XCTAssertEqual(questions(history), ["q-1: Нужен рюкзак", "nil: Для города\nдо 3000"])
    }

    func testUnusableItemsAreSkipped() throws {
        let history = try XCTUnwrap(ShoppingHistory.fromJson(assistantJson(#"""
        {
          "items": [
            {"role": "user", "content": "  "},
            {"role": "assistant", "id": "a-1"},
            {"role": "system", "content": "hidden"},
            "not an object",
            \#(answer)
          ]
        }
        """#)))

        XCTAssertEqual(history.items.count, 1)
        guard case let .answer(response, _)? = history.items.first else {
            return XCTFail("Expected an answer, got \(history.items)")
        }
        XCTAssertEqual(response.messageFormat, .plainText)
    }

    func testMissingItemsBreakTheContract() {
        XCTAssertNil(ShoppingHistory.fromJson(assistantJson(#"{"messageFormat": "markdown"}"#)))
        XCTAssertEqual(ShoppingHistory.fromJson(assistantJson(#"{"items": []}"#))?.items.count, 0)
    }
}

final class AssistantAnalyticsTests: XCTestCase {

    private func response(assistantMessageId: String?, messageId: String?) -> ShoppingGenerateResponse {
        let quoted = { (value: String?) in value.map { "\"\($0)\"" } ?? "null" }
        return ShoppingGenerateResponse.fromJson(assistantJson(
            #"{"assistantMessageId": \#(quoted(assistantMessageId)), "messageId": \#(quoted(messageId))}"#
        ))
    }

    func testErrorCodePrefersServerCode() {
        let failure = AssistantApiFailure(.rateLimited, status: 429, serverCode: "TOO_MANY_REQUESTS")

        XCTAssertEqual(failure.analyticsCode, "TOO_MANY_REQUESTS")
        XCTAssertEqual(failure.analyticsMessage, "RateLimited HTTP 429 TOO_MANY_REQUESTS")
    }

    func testErrorCodeFallsBackToSnakeCaseSdkCode() {
        XCTAssertEqual(AssistantApiFailure(.rateLimited).analyticsCode, "rate_limited")
        XCTAssertEqual(AssistantApiFailure(.invalidConfiguration).analyticsCode, "invalid_configuration")
        XCTAssertEqual(AssistantApiFailure(.server, status: 503).analyticsCode, "server")
    }

    func testAnswerIdFallsBackToServerMessageId() {
        XCTAssertEqual(response(assistantMessageId: "answer-1", messageId: "message-1").answerId, "answer-1")
        XCTAssertEqual(response(assistantMessageId: " ", messageId: "message-1").answerId, "message-1")
        XCTAssertNil(response(assistantMessageId: nil, messageId: nil).answerId)
    }

    func testSuggestionIdMatchesOtherPlatforms() {
        XCTAssertEqual(
            nameBasedUUID("thread-42\u{0}quick_question\u{0}1\u{0}Подберите рюкзак"),
            "ba80d576-a18d-3522-a32c-ea128c852f72"
        )
    }

    func testTimestampIsUtcWithMilliseconds() {
        XCTAssertEqual(
            AssistantAnalytics.isoTimestamp(Date(timeIntervalSince1970: 1_794_564_060.25)),
            "2026-11-13T10:01:00.250Z"
        )
    }
}

final class AssistantMarkdownTests: XCTestCase {

    private func plain(_ text: String) -> AssistantTextSpan { AssistantTextSpan(text: text) }
    private func bold(_ text: String) -> AssistantTextSpan { AssistantTextSpan(text: text, bold: true) }
    private func italic(_ text: String) -> AssistantTextSpan { AssistantTextSpan(text: text, italic: true) }
    private func link(_ url: String) -> AssistantTextSpan { AssistantTextSpan(text: url, url: url) }

    private func markdown(_ text: String) -> [AssistantTextBlock] {
        AssistantMarkdown.parse(text, format: .markdown)
    }

    func testSampleAnswerIsParsedAndCopiedWithoutMarkup() {
        let text = "**Рюкзак** и _чехол_.\\*\n\n- Лёгкий\n- С отделением\n\n" +
            "3. Проверьте размер\n4. Выберите цвет\n\nhttps://shop.example/help"

        let blocks = markdown(text)

        XCTAssertEqual(blocks, [
            .paragraph([bold("Рюкзак"), plain(" и "), italic("чехол"), plain(".*")]),
            .bulletList([[plain("Лёгкий")], [plain("С отделением")]]),
            .orderedList(start: 3, delimiter: ".", items: [[plain("Проверьте размер")], [plain("Выберите цвет")]]),
            .paragraph([link("https://shop.example/help")]),
        ])
        XCTAssertEqual(
            AssistantMarkdown.plainText(blocks),
            "Рюкзак и чехол.*\n\n• Лёгкий\n• С отделением\n\n3. Проверьте размер\n4. Выберите цвет\n\n" +
                "https://shop.example/help"
        )
    }

    func testBlankLineSeparatesParagraphsAndSingleLineBreakIsKept() {
        XCTAssertEqual(
            markdown("Первая\nвторая\n\nТретья"),
            [.paragraph([plain("Первая\nвторая")]), .paragraph([plain("Третья")])]
        )
    }

    func testWindowsLineBreaksAreNormalized() {
        XCTAssertEqual(
            markdown("Первая\r\nвторая\r\n\r\nТретья"),
            [.paragraph([plain("Первая\nвторая")]), .paragraph([plain("Третья")])]
        )
    }

    func testBothBoldAndItalicMarkersAreSupported() {
        XCTAssertEqual(
            markdown("**a** __b__ *c* _d_"),
            [.paragraph([bold("a"), plain(" "), bold("b"), plain(" "), italic("c"), plain(" "), italic("d")])]
        )
    }

    func testNestedEmphasisCombinesStyles() {
        XCTAssertEqual(
            markdown("**жирный *и курсив***"),
            [.paragraph([bold("жирный "), AssistantTextSpan(text: "и курсив", bold: true, italic: true)])]
        )
        XCTAssertEqual(
            markdown("***оба***"),
            [.paragraph([AssistantTextSpan(text: "оба", bold: true, italic: true)])]
        )
    }

    func testArithmeticAsterisksStayLiteral() {
        XCTAssertEqual(markdown("5 * 3 = 15"), [.paragraph([plain("5 * 3 = 15")])])
    }

    func testUnderscoresInsideWordsAndArticleNumbersStayLiteral() {
        let text = "Артикул BAG_20_L и snake_case_name"
        XCTAssertEqual(markdown(text), [.paragraph([plain(text)])])
    }

    func testUnclosedMarkersStayLiteral() {
        XCTAssertEqual(markdown("**не закрыто и * звезда"), [.paragraph([plain("**не закрыто и * звезда")])])
    }

    func testBackslashEscapesAsciiPunctuationOnly() {
        XCTAssertEqual(
            markdown("\\*не курсив\\* и \\_тоже\\_ C:\\Users"),
            [.paragraph([plain("*не курсив* и _тоже_ C:\\Users")])]
        )
    }

    func testBulletMarkersAreRecognized() {
        XCTAssertEqual(
            markdown("- один\n* два\n+ три"),
            [.bulletList([[plain("один")], [plain("два")], [plain("три")]])]
        )
    }

    func testOrderedListKeepsStartNumberAndDelimiter() {
        let blocks = markdown("3) три\n4) четыре")

        XCTAssertEqual(blocks, [.orderedList(start: 3, delimiter: ")", items: [[plain("три")], [plain("четыре")]])])
        XCTAssertEqual(AssistantMarkdown.plainText(blocks), "3) три\n4) четыре")
    }

    func testOnlyListStartingAtOneInterruptsParagraph() {
        XCTAssertEqual(markdown("Итоги\n2024. Был хорошим"), [.paragraph([plain("Итоги\n2024. Был хорошим")])])
        XCTAssertEqual(
            markdown("Шаги:\n1. Открыть"),
            [.paragraph([plain("Шаги:")]), .orderedList(start: 1, delimiter: ".", items: [[plain("Открыть")]])]
        )
    }

    func testTextAfterListStartsNewParagraph() {
        XCTAssertEqual(markdown("- пункт\nИтог"), [.bulletList([[plain("пункт")]]), .paragraph([plain("Итог")])])
    }

    func testHeadingsTablesAndHtmlStayText() {
        let text = "# Заголовок\n| a | b |\n<b>жирный</b> <script>alert(1)</script>"
        XCTAssertEqual(markdown(text), [.paragraph([plain(text)])])
    }

    func testMarkdownLinkSyntaxStaysTextAndOnlyUrlIsClickable() {
        XCTAssertEqual(
            markdown("[Доставка](https://shop.example/delivery)"),
            [.paragraph([plain("[Доставка]("), link("https://shop.example/delivery"), plain(")")])]
        )
    }

    func testUrlTrailingPunctuationIsNotPartOfLink() {
        XCTAssertEqual(
            markdown("См. https://shop.example/a."),
            [.paragraph([plain("См. "), link("https://shop.example/a"), plain(".")])]
        )
    }

    func testBalancedBracketsAndUnderscoresStayInsideUrl() {
        let url = "https://ru.wikipedia.org/wiki/Foo_(bar)?q=a_b_c"
        XCTAssertEqual(markdown(url), [.paragraph([link(url)])])
    }

    func testOnlyAbsoluteHttpUrlsAreClickable() {
        let text = "javascript:alert(1) ftp://shop.example https:// xhttps://shop.example"
        XCTAssertEqual(markdown(text), [.paragraph([plain(text)])])
    }

    func testPlainTextKeepsMarkupAndLinksUrls() {
        XCTAssertEqual(
            AssistantMarkdown.parse("**не жирный**\n\n- не список https://shop.example/a.", format: .plainText),
            [.paragraph([plain("**не жирный**\n\n- не список "), link("https://shop.example/a"), plain(".")])]
        )
    }

    func testOnlyMarkdownValueSelectsMarkdown() {
        XCTAssertEqual(AssistantMessageFormat("markdown"), .markdown)
        XCTAssertEqual(AssistantMessageFormat("plain_text"), .plainText)
        XCTAssertEqual(AssistantMessageFormat(nil), .plainText)
        XCTAssertEqual(AssistantMessageFormat("html"), .plainText)
    }
}
