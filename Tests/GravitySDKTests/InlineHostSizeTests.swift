import XCTest
import SwiftUI
@testable import GravitySDK

@MainActor final class InlineHostSizeTests: XCTestCase {
    private func response(height: Int?, empty: Bool = false) -> [[String: Any]] {
        var variables: [String: Any] = ["elements": [["type": "text", "text": "inline"]]]
        if let height { variables["frameUI"] = ["container": ["style": ["size": ["height": height]]]] }
        let content: [String: Any] = ["contentId": "c", "deliveryMethod": "inline", "contentType": "native", "variables": variables]
        return empty ? [] : [["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [content]]]]]
    }

    private func page(_ name: String) -> PageContext { PageContext(type: .other, data: [], location: name) }

    private func withPlacement(uikit: Bool, _ body: (RecordingServer, _ update: @escaping (String, CGFloat?) -> Void,
                                                     _ height: @escaping () -> CGFloat, _ loads: @escaping () -> Int) async throws -> Void) async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.proxyUrl = server.url
        var loads = 0
        let host: UIViewController
        let update: (String, CGFloat?) -> Void
        let height: () -> CGFloat
        if uikit {
            host = UIViewController()
            let inline = GravityInlineView(selector: "s")
            inline.onLoaded = { XCTAssertTrue(Thread.isMainThread); loads += 1 }
            inline.translatesAutoresizingMaskIntoConstraints = false
            host.view.addSubview(inline)
            NSLayoutConstraint.activate([inline.topAnchor.constraint(equalTo: host.view.topAnchor),
                inline.leadingAnchor.constraint(equalTo: host.view.leadingAnchor), inline.widthAnchor.constraint(equalToConstant: 320)])
            update = { inline.contentHeight = $1; inline.initialize(pageContext: self.page($0)) }
            height = { inline.layoutIfNeeded(); host.view.layoutIfNeeded(); return inline.bounds.height }
        } else {
            func placement(_ name: String, _ height: CGFloat?) -> GravityInlineSwiftUIView {
                var view = GravityInlineSwiftUIView(selector: "s", pageContext: page(name))
                view.contentHeight = height
                view.onLoaded = { XCTAssertTrue(Thread.isMainThread); loads += 1 }
                return view
            }
            var measured: CGFloat = -1
            func root(_ name: String, _ height: CGFloat?) -> AnyView {
                AnyView(VStack(spacing: 0) {
                    placement(name, height).background(GeometryReader { geometry in
                        Color.clear.onAppear { measured = geometry.size.height }
                            .onChange(of: geometry.size.height) { measured = $0 }
                    })
                    Spacer(minLength: 0)
                })
            }
            let controller = UIHostingController(rootView: AnyView(Color.clear))
            host = controller
            update = { controller.rootView = root($0, $1) }
            height = { measured }
        }
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await body(server, update, height, { loads })
    }

    private func wait(_ message: String, _ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<150 where !condition() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    func testHostHeightWinsIsReservedWhileLoadingAndCollapsesWithoutContent() async throws {
        for uikit in [true, false] {
            try await withPlacement(uikit: uikit) { server, update, height, loads in
                let name = uikit ? "uikit" : "swiftui"
                server.reset(content: self.response(height: 40))
                server.holdNextResponse()
                update("/first", 130)
                await self.wait("\(name) reserves the height: \(height())") { height() == 130 }
                await self.wait("\(name) requested") { server.recorded.contains { $0.path == "/choose" } }
                XCTAssertEqual(loads(), 0, name)
                server.releaseHeldResponses()
                await self.wait("\(name) loaded") { loads() == 1 }
                await self.wait("\(name) keeps the host height: \(height())") { height() == 130 }

                update("/first", 90)
                await self.wait("\(name) follows a new height: \(height())") { height() == 90 }
                update("/first", nil)
                await self.wait("\(name) returns to the campaign height: \(height())") { height() == 40 }
                XCTAssertEqual(loads(), 1, "\(name): a height change does not reload")

                server.reset(content: self.response(height: 40, empty: true))
                update("/empty", 130)
                await self.wait("\(name) collapses: \(height())") { height() == 0 && !server.recorded.isEmpty }
                XCTAssertEqual(loads(), 1, "\(name): nothing to show")

                server.reset(content: self.response(height: nil))
                update("/no-height", 130)
                await self.wait("\(name) loaded again") { loads() == 2 }
                await self.wait("\(name) sizes content without a campaign height: \(height())") { height() == 130 }
            }
        }
    }

    func testContentOfTheNextUserDoesNotInheritTheCampaignHeight() async throws {
        for uikit in [true, false] {
            try await withPlacement(uikit: uikit) { server, update, height, loads in
                let name = uikit ? "uikit" : "swiftui"
                server.reset(content: self.response(height: 140))
                update("/page", nil)
                await self.wait("\(name) loaded: \(height())") { loads() == 1 && height() == 140 }
                server.reset(content: self.response(height: nil))
                GravitySDK.instance.setUser(userId: "next", sessionId: "session")
                await self.wait("\(name) reloaded") { loads() == 2 }
                // Without a campaign height UIKit needs `contentHeight`; SwiftUI measures the content.
                await self.wait("\(name) height: \(height())") { uikit ? height() == 0 : (1..<140).contains(height()) }
            }
        }
    }

    func testUIKitReservesTheHeightBeforeTheFirstRenderAndWhileDetached() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.proxyUrl = server.url
        server.reset(content: response(height: 40))
        let inline = GravityInlineView(selector: "s")
        var loads = 0
        inline.onLoaded = { loads += 1 }
        inline.contentHeight = 130
        XCTAssertEqual(inline.intrinsicContentSize.height, 130)
        inline.contentHeight = nil
        XCTAssertEqual(inline.intrinsicContentSize.height, 0)
        inline.contentHeight = 130
        inline.initialize(pageContext: page("/first"))
        XCTAssertEqual(inline.systemLayoutSizeFitting(CGSize(width: 320, height: 0)).height, 130)

        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.addSubview(inline)
        await wait("loaded") { loads == 1 }
        inline.removeFromSuperview()
        inline.initialize(pageContext: page("/second"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(inline.intrinsicContentSize.height, 130, "a reload that waits for the window")
        host.view.addSubview(inline)
        await wait("loaded again") { loads == 2 }
        XCTAssertEqual(inline.intrinsicContentSize.height, 130)
    }

    private func withTable(_ body: (RecordingServer, InlineRows, CountingTable) async throws -> Void) async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.proxyUrl = server.url
        let rows = InlineRows()
        let table = CountingTable(frame: UIScreen.main.bounds)
        table.dataSource = rows
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 44
        let host = UIViewController()
        host.view = table
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        rows.show = { window.makeKeyAndVisible() }
        defer { window.isHidden = true; window.rootViewController = nil; rows.show = {} }
        try await body(server, rows, table)
    }

    private func answer(_ server: RecordingServer, height: Int?, empty: Bool = false) {
        let data = response(height: height, empty: empty)
        server.setResponseHandler { _ in .init(json: ["user": ["uid": "u", "ses": "s"], "data": data]) }
    }

    private func expectRow(_ expected: CGFloat, _ rows: InlineRows, _ table: UITableView, _ message: String,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        // A late callback must not restore the previous height.
        try await Task.sleep(nanoseconds: 200_000_000)
        table.layoutIfNeeded()
        XCTAssertEqual(rows.inline.intrinsicContentSize.height, expected, message, file: file, line: line)
        XCTAssertEqual(rows.cell.bounds.height, expected, accuracy: 1, message, file: file, line: line)
    }

    func testHostHeightUpdatesTheTableOnlyWhenItChanges() async throws {
        try await withTable { server, rows, table in
            self.answer(server, height: 90)
            rows.inline.contentHeight = 130
            rows.inline.initialize(pageContext: self.page("/table"))
            rows.show()
            await self.wait("loaded") { rows.loads == 1 }
            XCTAssertEqual(table.updates, 0, "the height was known before the first layout")
            try await self.expectRow(130, rows, table, "initial")
            for (index, height) in [60, 200, 91].enumerated() {
                rows.inline.contentHeight = CGFloat(height)
                try await self.expectRow(CGFloat(height), rows, table, "changed to \(height)")
                XCTAssertEqual(table.updates, index + 1)
            }
            rows.inline.contentHeight = nil
            try await self.expectRow(90, rows, table, "campaign height again")
        }
    }

    func testHostHeightInATableCollapsesWithoutContentAndReturns() async throws {
        try await withTable { server, rows, table in
            self.answer(server, height: 90)
            rows.inline.contentHeight = 130
            rows.inline.initialize(pageContext: self.page("/first"))
            rows.show()
            await self.wait("loaded") { rows.loads == 1 }
            self.answer(server, height: nil, empty: true)
            rows.inline.initialize(pageContext: self.page("/empty"))
            await self.wait("collapsed") { rows.inline.intrinsicContentSize.height == 0 }
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(rows.inline.intrinsicContentSize.height, 0)
            self.answer(server, height: 90)
            rows.inline.initialize(pageContext: self.page("/third"))
            await self.wait("loaded again") { rows.loads == 2 }
            try await self.expectRow(130, rows, table, "content returned")
        }
    }

    func testNewCampaignHeightResizesTheRow() async throws {
        try await withTable { server, rows, table in
            self.answer(server, height: 90)
            rows.inline.initialize(pageContext: self.page("/first"))
            rows.show()
            await self.wait("loaded") { rows.loads == 1 }
            try await self.expectRow(90, rows, table, "first")
            for (index, height) in [50, 160].enumerated() {
                self.answer(server, height: height)
                rows.inline.initialize(pageContext: self.page("/next\(index)"))
                await self.wait("loaded again") { rows.loads == index + 2 }
                try await self.expectRow(CGFloat(height), rows, table, "campaign height \(height)")
            }
        }
    }

    func testCampaignHeightUpdatesTheTableAsOftenAsBefore() async throws {
        try await withTable { server, rows, table in
            self.answer(server, height: 90)
            rows.inline.initialize(pageContext: self.page("/first"))
            rows.show()
            for load in 1...3 {
                if load > 1 { rows.inline.initialize(pageContext: self.page("/\(load)")) }
                await self.wait("loaded") { rows.loads == load }
                try await self.expectRow(90, rows, table, "load \(load)")
                // One update for the first load and two for each reload, as before host heights existed.
                XCTAssertEqual(table.updates, 2 * load - 1)
            }
            rows.inline.contentHeight = nil
            XCTAssertEqual(table.updates, 5, "nothing changed")
        }
    }

    func testScrollingReusedCellsWithoutHostHeightKeepsTableUpdatesLow() async throws {
        try await withTable { server, rows, table in
            self.answer(server, height: 90)
            let source = ReusedInlineRows(page: self.page("/reused"))
            table.dataSource = source
            table.register(ReusedInlineCell.self, forCellReuseIdentifier: "inline")
            rows.show()
            await self.wait("loaded") { source.loads > 0 }
            for step in 0..<120 {
                let y = CGFloat(step < 60 ? step : 120 - step) * 40
                table.contentOffset.y = min(y, max(0, table.contentSize.height - table.bounds.height))
                try await Task.sleep(nanoseconds: 8_000_000)
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertLessThanOrEqual(table.updates, 2 * source.configured)
            XCTAssertTrue(table.visibleCells.allSatisfy { abs($0.bounds.height - 90) <= 1 })
        }
    }

    func testHostHeightSetInAVisibleCellBeforeInitializeResizesTheRow() async throws {
        try await withTable { _, rows, table in
            rows.show()
            await self.wait("shown") { rows.cell.window != nil }
            rows.inline.contentHeight = 130
            try await self.expectRow(130, rows, table, "not initialized yet")
        }
    }
}

private final class CountingTable: UITableView {
    var updates = 0
    override func beginUpdates() { updates += 1; super.beginUpdates() }
}

private final class ReusedInlineCell: UITableViewCell {
    let inline = GravityInlineView(selector: "s")

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        inline.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(inline)
        NSLayoutConstraint.activate([
            inline.topAnchor.constraint(equalTo: contentView.topAnchor),
            inline.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            inline.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            inline.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor private final class ReusedInlineRows: NSObject, UITableViewDataSource {
    let page: PageContext
    var loads = 0
    var configured = 0

    init(page: PageContext) { self.page = page }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 40 }
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        configured += 1
        let cell = tableView.dequeueReusableCell(withIdentifier: "inline", for: indexPath) as! ReusedInlineCell
        // Each row is its own page, so a reused cell loads again.
        cell.inline.onLoaded = { [weak self] in self?.loads += 1 }
        cell.inline.initialize(pageContext: PageContext(type: .other, data: [], location: page.location + "\(indexPath.row)"))
        return cell
    }
}

@MainActor private final class InlineRows: NSObject, UITableViewDataSource {
    let cell = UITableViewCell()
    let inline = GravityInlineView(selector: "s")
    var loads = 0
    var show: () -> Void = {}

    override init() {
        super.init()
        inline.onLoaded = { [weak self] in self?.loads += 1 }
        inline.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(inline)
        NSLayoutConstraint.activate([
            inline.topAnchor.constraint(equalTo: cell.contentView.topAnchor),
            inline.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor),
            inline.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor),
            inline.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor)
        ])
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 1 }
    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell { cell }
}
