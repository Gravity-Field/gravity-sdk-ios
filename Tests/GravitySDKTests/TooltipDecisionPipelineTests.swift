import SwiftUI
import UIKit

@testable import GravitySDK

#if !CANONICAL_HOSTED
  import XCTest
#endif

@MainActor private func canonicalLog(_ message: String) {
  #if CANONICAL_HOSTED
    HostedPresentationTests.log(message)
  #else
    print(message)
  #endif
}

/// Executes schema v2 operations against the request/presentation pipeline. Expectations
/// are read only by assertOutcome, never by scene construction or operation execution.
@MainActor private final class CanonicalTooltipScene {
  let test: XCTestCase
  let input: [String: Any]
  let fixture = TemporarySDKFixture(apiKey: UUID().uuidString, section: "canonical")
  let clock = CanonicalTooltipClock()
  let server: RecordingServer
  let window: CanonicalTooltipWindow
  let tabs = UITabBarController()
  let host = UIViewController()
  let away = UIViewController()
  let environment = TooltipEnvironment()
  var sdk: GravitySDK!
  var anchors: [String: GravityAnchorView] = [:]
  var registrations: [String: GravityAnchorRegistration] = [:]
  var clips: [String: UIView] = [:]
  var order: [String] = []
  var requests: [String: Int] = [:]
  var labeled = Set<Int>()
  var tasks: [String: Task<Void, Never>] = [:]
  var events: [[String: String]] = []
  var snapshots: [String: [String: Any]] = [:]
  var preparationCalls = 0
  var announcements: [String] = []
  var actionCalls: [String] = []
  var hostDismissals: [String] = []
  var lastDismissal: Bool?
  var lastBack: Bool?
  var lastEscape: Bool?
  var hostTapCount = 0
  var transitioning = false
  var visibleFrame = false
  var inTurn = false
  var holdPreparation = false
  var preparationContinuation: CheckedContinuation<Void, Never>?
  var callbackOperations: [String: [[String: Any]]] = [:]
  var afterCallback: ((String) -> Void)?
  var presentations: [GravityTooltipPresentation] = []
  var overlayIDs = Set<ObjectIdentifier>()
  var maximumAttached = 0
  var firstShownFrame: Int?
  var frameCount = 0
  var transitions: [String] = []
  var lastState = ""
  var extra: [String: Any] = [:]
  let page = PageContext(type: .homepage, data: [], location: "homepage")

  init(test: XCTestCase, input: [String: Any]) throws {
    self.test = test
    self.input = input
    server = try RecordingServer()
    window = CanonicalTooltipWindow(
      frame: Self.rect(input["screenRect"] ?? ["x": 0, "y": 0, "width": 400, "height": 800]))
  }

  static func rect(_ value: Any) -> CGRect {
    let d = (value as! [String: Any]).mapValues { ($0 as! NSNumber).doubleValue }
    return CGRect(x: d["x"]!, y: d["y"]!, width: d["width"]!, height: d["height"]!)
  }
  func start() async throws {
    try await server.start()
    server.deferChooses = true
    let timing = PresentationTiming(
      now: { [clock] in clock.time }, sleep: { [clock] ns in try await clock.sleep(ns) })
    sdk = fixture.initialize(
      GravitySDK(
        apiKey: fixture.apiKey, section: fixture.section,
        gravityEventCallback: { [weak self] event in
          MainActor.assumeIsolated { self?.callback(event) }
        }, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
        inAppPreparation: InAppPreparation { [weak self] content, _ in
          guard let self else { return content }
          self.preparationCalls += 1
          if self.holdPreparation {
            await withCheckedContinuation { self.preparationContinuation = $0 }
          }
          return content
        },
        visibleImpressionStore: VisibleImpressionStore(
          fileURL: fixture.root.appendingPathComponent("visible.json")),
        presentationTiming: timing))
    sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
    environment.observeFrame = { [clock] action in clock.observe(action) }
    environment.schedule = { [clock] delay, action in clock.schedule(delay, action) }
    environment.transitioning = { [weak self] in self?.transitioning ?? false }
    environment.visible = { [weak self] in self?.visibleFrame ?? false }
    environment.measure = { [weak self] limit in
      let intrinsic = self?.input["bodyIntrinsicSize"] as? [String: Double]
      return CGSize(width: limit.width, height: intrinsic?["height"] ?? 80)
    }
    environment.announce = { [weak self] _, _, text in self?.announcements.append(text) }
    environment.closeAction = { [input] in
      let locale = input["locale"] as? String ?? "en"
      let path = TooltipStrings.bundle.path(forResource: locale, ofType: "lproj")!
      return NSLocalizedString("gravity.tooltip.close", bundle: Bundle(path: path)!, comment: "")
    }
    sdk.tooltipEnvironment = environment
    if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
      window.windowScene = scene
    }
    environment.created = { [weak self] p in self?.presentations.append(p) }
    host.view = CanonicalTooltipHostView(frame: window.bounds)
    tabs.setViewControllers([host, away], animated: false)
    tabs.tabBar.isHidden = true
    window.rootViewController = tabs
    window.makeKeyAndVisible()
    host.view.frame = window.bounds
    window.layoutIfNeeded()
    let native = host.view.safeAreaInsets
    host.additionalSafeAreaInsets = UIEdgeInsets(
      top: -native.top, left: -native.left, bottom: -native.bottom, right: -native.right)
    host.view.layoutIfNeeded()
    for a in input["anchors"] as? [[String: Any]] ?? [] { register(a) }
    await drain()
  }

  func stop() async {
    afterCallback = nil
    preparationContinuation?.resume()
    preparationContinuation = nil
    for task in tasks.values { task.cancel() }
    for p in presentations { p.invalidate() }
    for a in anchors.values {
      a.removeFromSuperview()
      a.disposeRegistration()
    }
    for id in attachedContents {
      await withCheckedContinuation { c in sdk.dismissInApp(contentId: id) { _ in c.resume() } }
    }
    clock.cancelAll()
    await drain()
    server.stop()
    window.isHidden = true
    window.rootViewController = nil
  }
  func register(_ raw: [String: Any]) {
    let id = raw["id"] as! String
    let rect = Self.rect(raw["rect"]!)
    let clip = raw["clipRect"].flatMap { $0 is NSNull ? nil : Self.rect($0) } ?? rect
    let container = UIView(frame: clip)
    container.clipsToBounds = true
    let a = GravityAnchorView(selector: raw["selector"] as! String)
    a.initialize(pageContext: page)
    a.frame = rect.offsetBy(dx: -clip.minX, dy: -clip.minY)
    host.view.addSubview(container)
    container.addSubview(a)
    registrations[id] = a.anchorRegistration
    anchors[id] = a
    clips[id] = container
    order.append(id)
  }
  func setClip(_ id: String, _ rect: CGRect, anchorRect: CGRect? = nil) {
    guard let a = anchors[id], let container = clips[id] else {
      XCTFail("Missing anchor \(id)")
      return
    }
    let full = anchorRect ?? a.convert(a.bounds, to: window)
    container.frame = rect
    a.frame = full.offsetBy(dx: -rect.minX, dy: -rect.minY)
    a.anchorRegistration?.layoutChanged()
  }
  func callback(_ event: TrackingEvent) {
    var type: String?
    var content: String?
    if let e = event as? ContentImpressionEvent {
      type = "impression"
      content = e.content.contentId
    }
    if let e = event as? ContentVisibleImpressionEvent {
      type = "visible_impression"
      content = e.content.contentId
    }
    if let e = event as? ContentCloseEvent {
      type = "close"
      content = e.content.contentId
    }
    if let event = event as? CopyEvent { actionCalls.append(event.copiedValue) }
    guard let type, let content else { return }
    events.append(["type": type, "content": content])
    for op in callbackOperations.removeValue(forKey: type) ?? [] {
      if op["verb"] as? String == "change-identity" {
        sdk.setUser(userId: op["user"] as! String, sessionId: op["session"] as! String)
      } else {
        XCTFail("Unsupported synchronous callback operation")
      }
    }
    afterCallback?(type)
  }
  var choose: [RecordingServer.Request] { server.recorded.filter { $0.path.hasSuffix("/choose") } }
  func drain() async {
    // Drain the UI queue, repository tasks and loopback transport, without time/frame samples.
    for _ in 0..<8 { await Task.yield() }
    try? await Task.sleep(nanoseconds: 15_000_000)
    observe()
  }
  func observe() {
    if let p = sdk.currentTooltip, !presentations.contains(where: { $0 === p }) {
      presentations.append(p)
    }
    for p in presentations where p.overlayView.superview != nil {
      overlayIDs.insert(ObjectIdentifier(p))
    }
    maximumAttached = max(maximumAttached, attachedContents.count)
    if !attachedContents.isEmpty, firstShownFrame == nil { firstShownFrame = frameCount }
    if let p = presentations.last {
      let state =
        p.endedSilently && !p.presentation.isOpen
        ? "ended_silently" : p.overlayView.superview != nil ? (p.isHidden ? "hidden" : "shown") : ""
      if !state.isEmpty, state != lastState {
        transitions.append(state)
        lastState = state
      }
    }
  }
  var current: GravityTooltipPresentation? {
    sdk.currentTooltip?.presentation.isOpen == true ? sdk.currentTooltip : nil
  }
  var attachedContents: [String] {
    var ids = presentations.filter { $0.overlayView.superview != nil }.map { $0.content.contentId }
    var visited = Set<ObjectIdentifier>()
    func visit(_ controller: UIViewController) {
      guard visited.insert(ObjectIdentifier(controller)).inserted else { return }
      if controller.viewIfLoaded?.window != nil {
        if let host = controller as? UIHostingController<GravityModalContent> {
          ids.append(host.rootView.content.contentId)
        }
        if let host = controller as? UIHostingController<GravityFullScreenContent> {
          ids.append(host.rootView.content.contentId)
        }
        if let host = controller as? UIHostingController<GravityBottomSheetContent> {
          ids.append(host.rootView.content.contentId)
        }
        if let host = controller as? UIHostingController<GravitySnackbarContent> {
          ids.append(host.rootView.content.contentId)
        }
      }
      for child in controller.children { visit(child) }
      if let presented = controller.presentedViewController { visit(presented) }
    }
    visit(tabs)
    return ids
  }
  func frame() async {
    frameCount += 1
    visibleFrame = true
    let before = sdk.currentTooltip
    clock.frame()
    await drain()
    // Stability continuation may attach on this same explicit visible frame.
    if sdk.currentTooltip !== before { sdk.currentTooltip?.frame() }
    visibleFrame = false
    observe()
  }
  func response(_ op: [String: Any], empty: Bool = false) throws -> [String: Any] {
    let index = requests[op["request"] as! String]!
    let selector =
      ((choose[index].body["data"] as? [[String: Any]])?.first?["selector"] as? String) ?? "tip"
    if empty { return ["user": ["uid": "fixture", "ses": "fixture"], "data": []] }
    let id = op["content"] as! String
    var config = op["config"] as? [String: Any] ?? input["config"] as? [String: Any] ?? [:]
    config["frameUI"] = config["frameUI"] ?? ["container": [:]]
    config["onImpression"] = ["action": "impression"]
    config["onClose"] = ["action": "close"]
    config["elements"] = [["type": "text", "text": input["text"] as? String ?? "Tooltip text"]]
    if let elements = input["elements"] as? [[String: Any]] {
      config["elements"] = elements.map { element -> [String: Any] in
        let action = element["action"] as! [String: Any]
        XCTAssertEqual(action["verb"] as? String, "record-action")
        return [
          "type": "button", "text": element["id"]!,
          "onClick": [
            "action": "copy", "copyData": action["name"]!, "closeOnClick": action["closeOnClick"]!,
          ],
        ]
      }
    }
    let delivery = op["delivery"] as? String ?? "tooltip"
    let wireDelivery =
      delivery == "sheet" ? "bottom_sheet" : delivery == "fullscreen" ? "full_screen" : delivery
    let tracking: (String) -> [[String: Any]] = { content in
      ["impression", "visible_impression", "close", "open_step"].map {
        ["type": $0, "urls": [self.server.url + "/canonical/" + $0 + "/" + content]]
      }
    }
    var body: [String: Any] = [
      "contentId": id, "contentType": "native", "deliveryMethod": wireDelivery, "variables": config,
      "events": tracking(id),
    ]
    if delivery == "snackbar" { body["templateSystemName"] = "snackbar-1" }
    var contents = [body]
    // The response owns step content; open-step still routes through production action handling.
    for next in input["operations"] as? [[String: Any]] ?? []
    where next["verb"] as? String == "open-step" {
      contents.append([
        "contentId": next["nextContent"]!, "contentType": "native",
        "deliveryMethod": next["nextDelivery"]!, "step": next["step"]!,
        "variables": [
          "frameUI": ["container": [:]], "elements": [["type": "text", "text": "Next"]],
          "onImpression": ["action": "impression"], "onClose": ["action": "close"],
        ], "events": tracking(next["nextContent"] as! String),
      ])
    }
    return [
      "user": ["uid": "fixture", "ses": "fixture"],
      "data": [
        [
          "selector": selector,
          "payload": [
            [
              "campaignId": op["campaign"] as? String ?? "original-\(id)", "experienceId": "e",
              "variationId": "v", "decisionId": "d", "contents": contents,
            ]
          ],
        ]
      ],
    ]
  }
  func label(_ name: String) {
    if let index = choose.indices.first(where: { !labeled.contains($0) }) {
      requests[name] = index
      labeled.insert(index)
    }
  }
  func execute(_ op: [String: Any]) async throws {
    let verb = op["verb"] as! String
    switch verb {
    case "evaluate-request": anchors[op["anchor"] as! String]!.onReady()
    case "fetch-anchor":
      let a = anchors[op["anchor"] as! String]!
      tasks[op["request"] as? String ?? UUID().uuidString] = Task {
        await sdk.fetchAnchorContent(
          selector: a.selector, pageContext: page, host: WeakAnchorHost(host),
          requestingAnchor: a.anchorRegistration)
      }
    case "begin-public-request":
      tasks[op["request"] as! String] = Task {
        await sdk.fetchAnchorContent(
          selector: op["selector"] as! String, pageContext: page, viewController: host)
      }
    case "capture-request": break
    case "deliver-response", "deliver-empty-response":
      let name = op["request"] as! String
      guard let index = requests[name] else {
        XCTFail("No actual request labeled \(name)")
        return
      }
      server.deliverChoose(
        at: index, json: try response(op, empty: verb == "deliver-empty-response"))
      canonicalLog(
        "RESPONSE /choose request=\(name) status=200 content=\(op["content"] ?? "empty") delivery=\(op["delivery"] ?? "none")"
      )
      for _ in 0..<5 { await drain() }
    case "register-anchor": register(op["anchor"] as! [String: Any])
    case "set-anchor-clip": setClip(op["anchor"] as! String, Self.rect(op["rect"]!))
    case "move-anchor", "sample-frame":
      let id = op["anchor"] as! String
      let rect = Self.rect(op["rect"]!)
      setClip(id, rect, anchorRect: rect)
      if verb == "sample-frame" {
        transitioning = op["transitioning"] as? Bool ?? false
        await frame()
      }
    case "move-anchor-over-frames":
      let id = op["anchor"] as! String
      for _ in 0..<(op["count"] as! Int) {
        let rect = anchors[id]!.convert(anchors[id]!.bounds, to: window).offsetBy(
          dx: op["deltaX"] as! Double, dy: 0)
        setClip(id, rect, anchorRect: rect)
        clock.advance(((op["intervalMs"] as! NSNumber).doubleValue) / 1000)
        await frame()
      }
    case "remove-anchor":
      let a = anchors[op["anchor"] as! String]!
      a.removeFromSuperview()
      a.disposeRegistration()
    case "detach-anchor": anchors[op["anchor"] as! String]!.removeFromSuperview()
    case "reattach-anchor":
      let id = op["anchor"] as! String
      clips[id]!.addSubview(anchors[id]!)
    case "set-screen-current":
      tabs.selectedViewController = (op["current"] as! Bool) ? host : away
      for a in anchors.values { a.anchorRegistration?.layoutChanged() }
    case "set-visible-area":
      let rect = Self.rect(op["rect"]!)
      window.frame = CGRect(
        origin: .zero,
        size: CGSize(
          width: max(window.bounds.width, rect.maxX), height: max(window.bounds.height, rect.maxY)))
      host.additionalSafeAreaInsets = UIEdgeInsets(
        top: rect.minY, left: rect.minX, bottom: window.bounds.maxY - rect.maxY,
        right: window.bounds.maxX - rect.maxX)
      for a in anchors.values { a.anchorRegistration?.layoutChanged() }
    case "set-hosting-bars":
      let safe = host.view.safeAreaInsets
      let added = host.additionalSafeAreaInsets
      host.additionalSafeAreaInsets = UIEdgeInsets(
        top: (op["top"] as! Double) - safe.top + added.top, left: added.left,
        bottom: (op["bottom"] as! Double) - safe.bottom + added.bottom, right: added.right)
      host.view.layoutIfNeeded()
      for a in anchors.values { a.anchorRegistration?.layoutChanged() }
    case "set-transition": transitioning = op["running"] as! Bool
    case "render-frames":
      for _ in 0..<(op["count"] as! Int) {
        clock.advance(((op["intervalMs"] as! NSNumber).doubleValue) / 1000)
        if op["visible"] as? Bool == false {
          frameCount += 1
          let before = sdk.currentTooltip
          clock.frame()
          await drain()
          if sdk.currentTooltip !== before { sdk.currentTooltip?.frame() }
          observe()
        } else {
          await frame()
        }
      }
    case "advance-time": clock.advance((op["milliseconds"] as! Double) / 1000)
    case "snapshot":
      await drain()
      snapshots[op["label"] as! String] = observation()
    case "measure-visibility":
      let a = anchors[op["anchor"] as! String]!
      snapshots[op["label"] as! String] = [
        "eligible": a.anchorRegistration?.isEligibleForDelivery == true
      ]
    case "dismiss":
      let reason = op["reason"] as! String
      switch reason {
      case "body-tap": current?.bodyTap()
      case "dismiss-in-app": if let p = current { sdk.dismissInApp(contentId: p.content.contentId) }
      default:
        guard let tooltip = current else { break }
        let consumed =
          reason == "accessibility-escape"
          ? tooltip.overlayView.accessibilityPerformEscape() : tooltip.escape()
        lastDismissal = consumed
        if reason == "back" { lastBack = consumed } else { lastEscape = consumed }
        if !consumed { hostDismissals.append(reason) }
      }
    case "dismiss-content":
      await withCheckedContinuation { c in
        sdk.dismissInApp(contentId: op["content"] as! String) { _ in c.resume() }
      }
    case "pointer-down", "pointer-move", "pointer-up": pointer(op)
    case "activate-element":
      let element = current?.content.variables?.elements?.first {
        $0.text == op["element"] as? String
      }
      let action = try XCTUnwrap(element?.onClick)
      current?.action(action)
    case "open-step":
      current?.action(
        OnClickModel(
          action: .openStep, step: op["step"] as? Int, closeOnClick: op["closeOnClick"] as! Bool))
      try await Task.sleep(nanoseconds: 500_000_000)
    case "set-lock":
      if op["locked"] as! Bool { sdk.lockPresentation() } else { sdk.unlockPresentation() }
    case "hold-preparation": holdPreparation = true
    case "resume-preparation":
      holdPreparation = false
      preparationContinuation?.resume()
      preparationContinuation = nil
    case "begin-turn": inTurn = true
    case "end-turn": inTurn = false
    case "drain-tasks": break
    case "cancel-request": tasks[op["request"] as! String]?.cancel()
    case "mark-instance-user-closed":
      anchors[op["anchor"] as! String]!.anchorRegistration?.ended(silently: false)
    case "on-callback":
      callbackOperations[op["type"] as! String] = op["operations"] as? [[String: Any]]
    case "change-identity":
      sdk.setUser(userId: op["user"] as! String, sessionId: op["session"] as! String)
    case "attempt-resolved-presentation":
      let content = try makeContent(
        op["content"] as? String ?? "one", delivery: op["delivery"] as? String ?? "tooltip")
      _ = await sdk.prepareAndShowBackendContent(
        host, content, Campaign(), revision: sdk.currentPresentationRevision)
    case "present-format": try await presentFormat(op)
    case "compare-format-policy": try await comparePolicy(op)
    default: XCTFail("Unknown canonical operation \(verb)")
    }
    if !inTurn {
      await drain()
      if ["evaluate-request", "fetch-anchor", "begin-public-request", "capture-request"].contains(
        verb), let name = op["request"] as? String
      {
        // Loopback reception is bounded independently from virtual time.
        for _ in 0..<30 where choose.indices.allSatisfy({ labeled.contains($0) }) { await drain() }
        label(name)
        if verb == "capture-request" {
          XCTAssertNotNil(requests[name], "capture-request must label an existing choose")
        }
      }
    }
  }
  var pointerSequence = TooltipTapSequence()
  var pointerTarget: GravityTooltipPresentation?
  var pointerPassedToHost = false
  func pointer(_ op: [String: Any]) {
    let pointRaw = op["point"] as! [String: Double]
    let point = CGPoint(x: pointRaw["x"]!, y: pointRaw["y"]!)
    switch op["verb"] as! String {
    case "pointer-down":
      pointerTarget = current
      pointerPassedToHost = current?.overlayView.point(inside: point, with: nil) != true
      pointerSequence.begin(at: point, time: clock.time)
    case "pointer-move": pointerSequence.move(to: point)
    default:
      if pointerSequence.end(at: point, time: clock.time) {
        pointerTarget?.outsideTap(at: point)
        if pointerPassedToHost { hostTapCount += 1 }
      }
    }
  }
  func makeContent(_ id: String, delivery: String) throws -> CampaignContent {
    let method: DeliveryMethod =
      delivery == "sheet"
      ? .bottomSheet
      : delivery == "fullscreen"
        ? .fullScreen : delivery == "snackbar" ? .snackBar : DeliveryMethod.fromString(delivery)
    let v = try JSONDecoder().decode(
      Variables.self,
      from: JSONSerialization.data(withJSONObject: [
        "elements": [["type": "text", "text": "Format"]]
      ]))
    return CampaignContent(
      contentId: id, deliveryMethod: method, contentType: "native", step: nil, variables: v)
  }
  func presentFormat(_ op: [String: Any]) async throws {
    let delivery = op["delivery"] as! String
    let id = op["content"] as! String
    let before = choose.count
    let name = "format-\(id)"
    tasks[name] = Task {
      await sdk.fetchAnchorContent(selector: "tip", pageContext: page, viewController: host)
    }
    for _ in 0..<30 where choose.count == before { await drain() }
    if choose.count > before {
      label(name)
      server.deliverChoose(
        at: requests[name]!,
        json: try response(["request": name, "content": id, "delivery": delivery]))
      canonicalLog("RESPONSE /choose request=\(name) status=200 content=\(id) delivery=\(delivery)")
      await drain()
      for _ in 0..<3 { await frame() }
    }
    if delivery != "tooltip" {
      try await Task.sleep(nanoseconds: 500_000_000)
    }
    observe()
  }
  func comparePolicy(_ op: [String: Any]) async throws {
    for anchor in anchors.values {
      anchor.removeFromSuperview()
      anchor.disposeRegistration()
    }
    var results: [[String]] = []
    for subject in [op["reference"] as! String, op["subject"] as! String] {
      var observations: [String] = []
      for order in op["orders"] as! [String] {
        let scene = try CanonicalTooltipScene(test: test, input: input)
        try await scene.start()
        let deliveries = order == "subject-first" ? [subject, "snackbar"] : ["snackbar", subject]
        for (index, delivery) in deliveries.enumerated() {
          try await scene.presentFormat(["delivery": delivery, "content": "format-\(index)"])
          observations.append(
            "\(scene.attachedContents.count):\(scene.window.subviews.filter { $0.accessibilityIdentifier == "gravity.snackbar" }.count)"
          )
        }
        await scene.stop()
      }
      results.append(observations)
    }
    extra["policyEqualToReference"] = results[0] == results[1]
  }
  func observation() -> [String: Any] {
    let p = current
    let count: (String) -> Int = { type in self.events.filter { $0["type"] == type }.count }
    var result: [String: Any] = extra
    result["events"] = events
    result["chooseRequestsTotal"] = choose.count
    result["impressionCallbacks"] = count("impression")
    result["visibleImpressionCallbacks"] = count("visible_impression")
    result["closeCallbacks"] = count("close")
    result["closeEvents"] = server.recorded.filter { $0.path.hasPrefix("/canonical/close/") }.count
    result["preparationCalls"] = preparationCalls
    result["shown"] = p != nil && p?.isHidden == false
    result["attached"] = p?.overlayView.superview != nil
    result["attachedContents"] = attachedContents
    result["queue"] = sdk.queuedTooltipContents
    result["boundTo"] =
      order.first { anchors[$0]?.anchorRegistration?.id == p?.anchorID } as Any? ?? NSNull()
    result["endedSilently"] = registrations.values.contains { $0.wasClosedSilently }
    result["userClosedInstances"] = order.filter { registrations[$0]?.wasUserClosed == true }
    result["hostTapCount"] = hostTapCount
    // iOS maps the neutral Back signal to escape. The host spy deliberately
    // records forwarding without navigating (schema.expectations); explicit
    // set-screen-current operations alone change this scene's route.
    result["navigationCount"] = 0
    result["hostHandlerCalls"] = hostDismissals.count
    result["hostDismissalSignals"] = hostDismissals
    result["maximumSimultaneouslyAttached"] = maximumAttached
    result["trackingIfPerFrame"] = p?.isTracking == true
    result["transitions"] = transitions
    result["announcement"] = announcements.last ?? ""
    result["announcementCount"] = announcements.count
    result["closeAction"] = p?.overlayView.accessibilityCustomActions?.first?.name ?? ""
    result["accessibilityModal"] = p?.overlayView.accessibilityViewIsModal == true
    result["actionCalls"] = actionCalls
    result["sourceCloseCount"] =
      events.filter { $0["type"] == "close" && $0["content"] == "one" }.count
    result["sourceCloseEvents"] = server.recorded.filter { $0.path == "/canonical/close/one" }.count
    result["sourceImpressions"] =
      events.filter { $0["type"] == "impression" && $0["content"] == "one" }.count
    result["sourceOverlayInstances"] = presentations.filter { $0.content.contentId == "one" }.count
    result["sourceEndedSilently"] = presentations.first?.endedSilently == true
    result["sourceAttached"] = attachedContents.contains("one")
    result["secondNotAttached"] = !attachedContents.contains("two")
    result["finalCloseCount"] = server.recorded.filter { $0.path == "/canonical/close/two" }.count
    result["impressionsBeforeSecondDismissal"] = events.filter { $0["type"] == "impression" }
      .compactMap { $0["content"] }
    if let firstShownFrame { result["firstShownFrame"] = firstShownFrame }
    if let budget = p?.hiddenBudgetRemaining { result["hiddenBudgetRemainingMs"] = budget * 1000 }
    if let budget = sdk.pendingTooltipBudget { result["pendingBudgetRemainingMs"] = budget * 1000 }
    if let lastDismissal { result["dismissalConsumed"] = lastDismissal }
    if let lastBack { result["backConsumed"] = lastBack }
    if let lastEscape { result["escapeConsumed"] = lastEscape }
    if let g = p?.observedGeometry, let outer = g.rect, let tip = g.tip {
      result["side"] = g.direction.rawValue
      result["arrowTip"] = ["x": outer.minX + tip.x, "y": outer.minY + tip.y]
      var body = outer
      switch g.direction {
      case .bottom:
        body.origin.y += g.arrowHeight
        body.size.height -= g.arrowHeight
      case .top: body.size.height -= g.arrowHeight
      case .right:
        body.origin.x += g.arrowHeight
        body.size.width -= g.arrowHeight
      case .left: body.size.width -= g.arrowHeight
      }
      result["bodyFrame"] = [
        "x": body.minX, "y": body.minY, "width": body.width, "height": body.height,
      ]
    }
    return result
  }
}

@MainActor private final class CanonicalTooltipClock {
  var time: TimeInterval = 0
  var observers: [UUID: () -> Void] = [:]
  var timers: [UUID: (TimeInterval, () -> Void)] = [:]
  func observe(_ action: @escaping () -> Void) -> () -> Void {
    let id = UUID()
    observers[id] = action
    return { [weak self] in self?.observers[id] = nil }
  }
  func schedule(_ delay: TimeInterval, _ action: @escaping () -> Void) -> () -> Void {
    let id = UUID()
    timers[id] = (time + delay, action)
    return { [weak self] in self?.timers[id] = nil }
  }
  func frame() { for action in Array(observers.values) { action() } }
  func advance(_ delta: TimeInterval) {
    let end = ((time + delta) * 1000).rounded() / 1000
    while let first = timers.min(by: { $0.value.0 < $1.value.0 }), first.value.0 <= end {
      time = first.value.0
      timers[first.key] = nil
      first.value.1()
    }
    time = end
  }
  func sleep(_ nanos: UInt64) async throws {
    let id = UUID()
    try await withTaskCancellationHandler(
      operation: {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
          if Task.isCancelled {
            c.resume(throwing: CancellationError())
            return
          }
          timers[id] = (
            time + Double(nanos) / 1_000_000_000,
            {
              self.cancellations[id] = nil
              c.resume()
            }
          )
          cancellations[id] = { c.resume(throwing: CancellationError()) }
        }
        cancellations[id] = nil
      },
      onCancel: {
        Task { @MainActor in
          self.timers[id] = nil
          self.cancellations.removeValue(forKey: id)?()
        }
      })
  }
  var cancellations: [UUID: () -> Void] = [:]
  func cancelAll() {
    timers.removeAll()
    observers.removeAll()
    let pending = cancellations
    cancellations.removeAll()
    for cancel in pending.values { cancel() }
  }
}
private final class CanonicalTooltipWindow: UIWindow {
  override var safeAreaInsets: UIEdgeInsets { .zero }
}
private final class CanonicalTooltipHostView: UIView {
  override var safeAreaInsets: UIEdgeInsets { super.safeAreaInsets }
}

final class TooltipDecisionPipelineTests: XCTestCase {
  // These operations require foreground UIKit presentation/dismissal completion.
  // Keep the IDs explicit: a new host dependency must fail the manifest check.
  static let hostedOnlyIDs: Set<String> = [
    "TIP-D6-013", "TIP-D6-014",
    "TIP-D11-027", "TIP-D11-028", "TIP-D11-029", "TIP-D11-033",
  ]
  enum ContractInputError: Error { case unsupportedInstructions }

  func contractOperations(_ vector: [String: Any], verbs: [String]) throws -> [[String: Any]] {
    let input = vector["input"] as! [String: Any]
    let operations = try XCTUnwrap(input["operations"] as? [[String: Any]])
    guard operations.count == verbs.count,
      operations.compactMap({ $0["verb"] as? String }) == verbs
    else {
      throw ContractInputError.unsupportedInstructions
    }
    if verbs == ["render-arrow-outline"] {
      let style =
        (((input["config"] as? [String: Any])?["frameUI"] as? [String: Any])?["container"]
        as? [String: Any])?["style"] as? [String: Any]
      guard style?["outline"] == nil else { throw ContractInputError.unsupportedInstructions }
    }
    return operations
  }

  #if !CANONICAL_HOSTED
    @MainActor func testFailedReplacementImmediatelyReleasesQueuedOtherSelector() async throws {
      let scene = try CanonicalTooltipScene(
        test: self,
        input: [
          "anchors": [
            [
              "id": "a", "selector": "tip",
              "rect": ["x": 180, "y": 300, "width": 40, "height": 40],
            ],
            [
              "id": "b", "selector": "other",
              "rect": ["x": 180, "y": 400, "width": 40, "height": 40],
            ],
          ]
        ])
      try await scene.start()
      try await scene.execute(["verb": "evaluate-request", "anchor": "a", "request": "r1"])
      try await scene.execute([
        "verb": "deliver-response", "request": "r1", "content": "one", "delivery": "tooltip",
      ])
      try await scene.execute(["verb": "render-frames", "count": 3, "intervalMs": 0])
      try await scene.execute(["verb": "evaluate-request", "anchor": "b", "request": "r2"])
      try await scene.execute([
        "verb": "deliver-response", "request": "r2", "content": "queued", "delivery": "tooltip",
      ])
      XCTAssertEqual(scene.sdk.queuedTooltipContents, ["queued"])
      scene.afterCallback = { type in
        if type == "close", scene.events.last?["content"] == "one" {
          scene.anchors["a"]?.removeFromSuperview()
          scene.anchors["a"]?.disposeRegistration()
        }
      }
      try await scene.execute(["verb": "fetch-anchor", "anchor": "a", "request": "r3"])
      try await scene.execute([
        "verb": "deliver-response", "request": "r3", "content": "replacement",
        "delivery": "tooltip",
      ])
      await scene.frame()
      await scene.frame()
      // Finish stability and await the failed request directly, without a
      // helper drain that could incidentally release the FIFO first.
      scene.clock.frame()
      await scene.tasks["r3"]?.value
      XCTAssertTrue(
        scene.sdk.queuedTooltipContents.isEmpty,
        "Failed replacement must release the FIFO before its request completes")
      // Allow the selected entry's asynchronous preparation to finish without
      // advancing time, emitting another event or inventing a frame sample.
      await scene.drain()
      for _ in 0..<3 { await scene.frame() }
      XCTAssertEqual(scene.current?.content.contentId, "queued")
      XCTAssertEqual(
        scene.events.filter { $0["type"] == "close" && $0["content"] == "one" }.count, 1)
      XCTAssertFalse(
        scene.events.contains { $0["type"] == "impression" && $0["content"] == "replacement" })
      await scene.stop()
    }

    func testContractOperationsRejectUnknownDrawingAndReleaseVerbs() throws {
      for verb in ["render-arrow-outline", "inspect-release-contract"] {
        let vector: [String: Any] = ["input": ["operations": [["verb": "unknown-operation"]]]]
        XCTAssertThrowsError(try contractOperations(vector, verbs: [verb]))
      }
    }

    func testDrawingContractRejectsInventedOutlineObject() throws {
      let vector: [String: Any] = [
        "input": [
          "operations": [["verb": "render-arrow-outline"]],
          "config": ["frameUI": ["container": ["style": ["outline": ["width": 2]]]]],
        ]
      ]
      XCTAssertThrowsError(try contractOperations(vector, verbs: ["render-arrow-outline"]))
    }
    @MainActor func testReleaseContractUsesPublicAPI() async throws {
      let url = try XCTUnwrap(Bundle.module.url(forResource: "tooltip-decisions", withExtension: "json"))
      let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
      let vectors = try XCTUnwrap(root["vectors"] as? [[String: Any]])
      let vector = try XCTUnwrap(vectors.first { $0["id"] as? String == "TIP-D13-009" })
      try await releaseContract(vector)
    }

    @MainActor func testCanonicalPortableVectors() async throws {
      // Foreground companion: python3 scripts/test-hosted-presentations.py
      // 8A28B884-F0C7-4AE7-836B-FD3392E567B0 OUTPUT_DIR canonical
      try await runCanonicalVectors(includeHostedOnly: false)
    }

    @MainActor func testIdentityChangeDuringImpressionRemovesNewOverlaySynchronously() async throws
    {
      let scene = try CanonicalTooltipScene(
        test: self,
        input: [
          "anchors": [
            [
              "id": "a", "selector": "tip",
              "rect": ["x": 180, "y": 300, "width": 40, "height": 40],
            ]
          ]
        ])
      try await scene.start()
      scene.callbackOperations["impression"] = [
        ["verb": "change-identity", "user": "next", "session": "next"]
      ]
      scene.afterCallback = { type in
        if type == "impression" {
          XCTAssertNil(
            scene.presentations.last?.overlayView.superview,
            "Identity teardown must remove the newly attaching tooltip inside the callback")
        }
      }
      try await scene.execute(["verb": "evaluate-request", "anchor": "a", "request": "r"])
      try await scene.execute([
        "verb": "deliver-response", "request": "r", "content": "one", "delivery": "tooltip",
      ])
      try await scene.execute(["verb": "render-frames", "count": 3, "intervalMs": 0])
      XCTAssertTrue(
        scene.announcements.isEmpty,
        "Invalidated content must not be announced after a re-entrant identity change")
      XCTAssertEqual(scene.choose.count, 1)
      try await scene.execute(["verb": "set-screen-current", "screen": "home", "current": false])
      try await scene.execute(["verb": "set-screen-current", "screen": "home", "current": true])
      try await scene.execute(["verb": "render-frames", "count": 3, "intervalMs": 0])
      XCTAssertEqual(
        scene.choose.count, 2,
        "The retained silently invalidated instance re-arms once for the new identity on screen return"
      )
      await scene.stop()
    }

    @MainActor func testIdentityChangeWhileD5HiddenWaitsForScreenReturn() async throws {
      let scene = try CanonicalTooltipScene(
        test: self,
        input: [
          "anchors": [
            [
              "id": "a", "selector": "tip",
              "rect": ["x": 180, "y": 300, "width": 40, "height": 40],
            ]
          ]
        ])
      try await scene.start()
      try await scene.execute(["verb": "evaluate-request", "anchor": "a", "request": "r"])
      try await scene.execute([
        "verb": "deliver-response", "request": "r", "content": "one", "delivery": "tooltip",
      ])
      try await scene.execute(["verb": "render-frames", "count": 3, "intervalMs": 0])
      try await scene.execute([
        "verb": "set-anchor-clip", "anchor": "a",
        "rect": ["x": 180.0, "y": 300.0, "width": 40.0, "height": 0.0],
      ])
      XCTAssertEqual(scene.current?.isHidden, true)
      scene.sdk.setUser(userId: "new", sessionId: "new")
      await scene.drain()
      XCTAssertNil(scene.presentations.last?.overlayView.superview)
      XCTAssertFalse(scene.events.contains { $0["type"] == "close" })
      try await scene.execute([
        "verb": "set-anchor-clip", "anchor": "a",
        "rect": ["x": 180.0, "y": 300.0, "width": 40.0, "height": 40.0],
      ])
      try await scene.execute(["verb": "render-frames", "count": 3, "intervalMs": 0])
      XCTAssertEqual(scene.choose.count, 1, "Visibility alone is not a D8 screen return")
      try await scene.execute(["verb": "set-screen-current", "screen": "home", "current": false])
      try await scene.execute(["verb": "set-screen-current", "screen": "home", "current": true])
      try await scene.execute(["verb": "render-frames", "count": 3, "intervalMs": 0])
      XCTAssertEqual(scene.choose.count, 2)
      await scene.stop()
    }

    @MainActor func testScreenCoverDuringImpressionKeepsD5PresentationForReturn() async throws {
      let scene = try CanonicalTooltipScene(
        test: self,
        input: [
          "anchors": [
            [
              "id": "a", "selector": "tip",
              "rect": ["x": 180, "y": 300, "width": 40, "height": 40],
            ]
          ]
        ])
      try await scene.start()
      scene.afterCallback = { type in
        if type == "impression" {
          scene.tabs.selectedViewController = scene.away
          scene.anchors["a"]?.anchorRegistration?.layoutChanged()
        }
      }
      try await scene.execute(["verb": "evaluate-request", "anchor": "a", "request": "r"])
      try await scene.execute([
        "verb": "deliver-response", "request": "r", "content": "one", "delivery": "tooltip",
      ])
      try await scene.execute(["verb": "render-frames", "count": 3, "intervalMs": 0])
      XCTAssertEqual(
        scene.current?.isHidden, true,
        "A re-entrant route cover hides the retained presentation instead of invalidating it")
      scene.afterCallback = nil
      try await scene.execute(["verb": "set-screen-current", "screen": "home", "current": true])
      try await scene.execute(["verb": "render-frames", "count": 1, "intervalMs": 0])
      XCTAssertEqual(scene.current?.isHidden, false)
      XCTAssertEqual(scene.choose.count, 1)
      XCTAssertEqual(scene.events.filter { $0["type"] == "impression" }.count, 1)
      XCTAssertFalse(scene.events.contains { $0["type"] == "close" })
      await scene.stop()
    }
  #endif
  @MainActor func runCanonicalVectors(includeHostedOnly: Bool = true) async throws {
    let url = try XCTUnwrap(
      Bundle.module.url(forResource: "tooltip-decisions", withExtension: "json"))
    let root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    XCTAssertEqual(root["schemaVersion"] as? Int, 2)
    let vectors = root["vectors"] as! [[String: Any]]
    XCTAssertEqual(vectors.count, 119)
    let allIDs = Set(vectors.map { $0["id"] as! String })
    let foregroundVerbs: Set<String> = ["open-step", "compare-format-policy"]
    let declaredHostDependencies = Set(
      vectors.filter { vector in
        let input = vector["input"] as! [String: Any]
        let operations = input["operations"] as? [[String: Any]] ?? []
        if operations.contains(where: {
          foregroundVerbs.contains($0["verb"] as? String ?? "")
        }) {
          return true
        }
        // Tooltip-first gate vectors reject the second format before UIKit
        // presentation; those still run in the package suite.
        if let firstFormat = operations.first(where: { $0["verb"] as? String == "present-format" })
        {
          return firstFormat["delivery"] as? String != "tooltip"
        }
        return false
      }.map { $0["id"] as! String })
    XCTAssertEqual(
      declaredHostDependencies, Self.hostedOnlyIDs,
      "Foreground-only IDs must be reviewed explicitly")
    XCTAssertEqual(Self.hostedOnlyIDs.count, 6)
    XCTAssertTrue(Self.hostedOnlyIDs.isSubset(of: allIDs))
    let expectedIDs = includeHostedOnly ? allIDs : allIDs.subtracting(Self.hostedOnlyIDs)
    var executed = Set<String>()
    for vector in vectors where expectedIDs.contains(vector["id"] as! String) {
      let id = vector["id"] as! String
      XCTAssertTrue(executed.insert(id).inserted, "Duplicate canonical ID \(id)")
      for capability in vector["requires"] as? [String] ?? [] {
        XCTAssertEqual(capability, "inAppPreparation", "Unknown required capability in \(id)")
      }
      canonicalLog("CANONICAL BEGIN \(id)")
      do {
        switch vector["kind"] as! String {
        case "geometry": try TooltipDecisionFixtureTests().runGeometry(vector)
        case "scenario":
          let scene = try CanonicalTooltipScene(
            test: self, input: vector["input"] as! [String: Any])
          try await scene.start()
          do {
            for op in scene.input["operations"] as! [[String: Any]] { try await scene.execute(op) }
            let expected = vector["expectedOutcome"] as! [String: Any]
            assertFields(
              expected.filter { $0.key != "snapshots" }, actual: scene.observation(), path: id)
            for (label, value) in expected["snapshots"] as? [String: [String: Any]] ?? [:] {
              assertFields(value, actual: scene.snapshots[label] ?? [:], path: "\(id).\(label)")
            }
            canonicalLog(
              "WIRE \(id) choose=\(scene.choose.count) tracking=\(scene.server.recorded.filter { $0.path.hasPrefix("/canonical/") }.map(\.path)) callbacks=\(scene.events)"
            )
          } catch { XCTFail("\(id): \(error)") }
          await scene.stop()
        case "wire-contract": try wireContract(vector)
        case "release-contract": try await releaseContract(vector)
        case "drawing": try await drawing(vector)
        default: XCTFail("Unsupported canonical kind for \(id)")
        }
      } catch { XCTFail("\(id): \(error)") }
      canonicalLog("CANONICAL END \(id)")
    }
    XCTAssertEqual(executed, expectedIDs)
    XCTAssertEqual(
      executed.count, includeHostedOnly ? 119 : 113, "Every selected canonical ID must execute")
    canonicalLog("CANONICAL EXECUTED \(executed.count)")
  }
  func assertFields(_ expected: [String: Any], actual: [String: Any], path: String) {
    for (key, value) in expected {
      let name = path + "." + key
      guard let observed = actual[key] else {
        XCTFail("Missing observation \(name)")
        continue
      }
      if let nested = value as? [String: Any], let found = observed as? [String: Any] {
        assertFields(nested, actual: found, path: name)
      } else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        let found = observed as? NSNumber
      {
        let geometry = [
          "x", "y", "width", "height", "arrowWidth", "arrowHeight", "measurementWidth",
        ].contains(key)
        XCTAssertEqual(
          found.doubleValue, number.doubleValue, accuracy: geometry ? 0.5 : 0.00001, name)
      } else {
        XCTAssertTrue(
          NSDictionary(dictionary: ["value": observed]).isEqual(to: ["value": value]),
          "\(name): actual=\(observed), expected=\(value)")
      }
    }
  }
  func wireContract(_ vector: [String: Any]) throws {
    _ = try contractOperations(vector, verbs: ["parse-tooltip-config", "inspect-wire-enums"])
    let input = vector["input"] as! [String: Any]
    let variables = try JSONDecoder().decode(
      Variables.self, from: JSONSerialization.data(withJSONObject: input["payload"]!))
    XCTAssertEqual(TooltipSettings(variables: variables).direction, .bottom)
    let directions = ["left", "right", "top", "bottom"]
    XCTAssertEqual(directions.compactMap(TooltipDirection.init(rawValue:)).count, 4)
    XCTAssertNil(TooltipDirection(rawValue: "auto"))
    XCTAssertNil(try JSONDecoder().decode(Variables.self, from: Data("{}".utf8)).tooltipConfig)
    // Exhaustive switches make newly introduced backend direction/alignment
    // cases a compile failure until the compatibility baseline is reviewed.
    let wireDirections: [TooltipDirection] = [.top, .bottom, .left, .right]
    for direction in wireDirections {
      switch direction {
      case .top, .bottom, .left, .right: break
      }
    }
    let alignments: [TooltipAlignment] = [.start, .center, .end]
    for alignment in alignments {
      switch alignment {
      case .start, .center, .end: break
      }
    }
    assertFields(
      vector["expectedOutcome"] as! [String: Any],
      actual: [
        "resolvedDirection": TooltipSettings(variables: variables).direction.rawValue,
        "newValuesInExistingBackendFields": wireDirections.map(\.rawValue).filter {
          !directions.contains($0)
        },
        "newRequiredBackendFields": [String](),
      ], path: vector["id"] as! String)
  }
  @MainActor func releaseContract(_ vector: [String: Any]) async throws {
    _ = try contractOperations(vector, verbs: ["inspect-release-contract"])
    // The frozen vector retains historical field names; verify the public API contract.
    func isTooltip(_ method: DeliveryMethod) -> Bool {
      switch method {
      case .tooltip: return true
      case .modal, .bottomSheet, .fullScreen, .snackBar, .inline, .unknown: return false
      }
    }
    let fixture = TemporarySDKFixture()
    let server = try RecordingServer()
    try await server.start()
    let sdk = fixture.initialize(proxyUrl: server.url)
    sdk.setUser(userId: "local", sessionId: "session")
    let host = UIViewController()
    let window = UIWindow(frame: UIScreen.main.bounds)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      server.stop()
      withExtendedLifetime(fixture) {}
    }
    sdk.lockPresentation()
    await sdk.fetchAnchorContent(selector: "contract-tooltip", viewController: host)
    let lockedRequests = server.recorded.filter { $0.path == "/choose" }.count
    sdk.unlockPresentation()
    await sdk.fetchAnchorContent(selector: "contract-tooltip", viewController: host)
    let unlockedRequests = server.recorded.filter { $0.path == "/choose" }.count
    assertFields(
      vector["expectedOutcome"] as! [String: Any],
      actual: [
        "newDeliveryCaseDocumented": DeliveryMethod.fromString("tooltip") == .tooltip,
        "exhaustiveSwitchMigrationDocumented": isTooltip(.tooltip),
        "lockAppliesToTooltipsDocumented": lockedRequests == 0 && unlockedRequests == 1,
      ], path: vector["id"] as! String)
    await sdk.offlineEventQueue.stop()
  }
  @MainActor func drawing(_ vector: [String: Any]) async throws {
    let operations = try contractOperations(vector, verbs: ["render-arrow-outline"])
    let input = vector["input"] as! [String: Any]
    let config = input["config"] as! [String: Any]
    let scene = try CanonicalTooltipScene(
      test: self,
      input: [
        "config": config,
        "anchors": [
          ["id": "a", "selector": "tip", "rect": ["x": 180, "y": 300, "width": 40, "height": 40]]
        ],
      ])
    try await scene.start()
    do {
      try await scene.execute(["verb": "evaluate-request", "anchor": "a", "request": "r"])
      try await scene.execute([
        "verb": "deliver-response", "request": "r", "content": "one", "delivery": "tooltip",
      ])
      try await scene.execute(["verb": "render-frames", "count": 3, "intervalMs": 0])
      let p = try XCTUnwrap(scene.current)
      let layers = p.overlayView.layer.sublayers?.compactMap { $0 as? CAShapeLayer } ?? []
      let stroke = try XCTUnwrap(
        layers.first {
          $0.lineWidth == 1 && $0.strokeColor != nil && $0.path != nil
            && $0.path!.boundingBox.height == 8
        })
      var points: [CGPoint] = []
      var closed = false
      stroke.path?.applyWithBlock { element in
        if element.pointee.type == .closeSubpath {
          closed = true
        } else {
          points.append(element.pointee.points[0])
        }
      }
      XCTAssertEqual(points.count, 3)
      if points.count == 3 {
        let operation = operations[0]
        XCTAssertEqual(operation["side"] as? String, "bottom")
        let tip = operation["tip"] as! [String: Double]
        let base = operation["baseCenter"] as! [String: Double]
        XCTAssertEqual(base["x"]!, tip["x"]!, accuracy: 0.5)
        XCTAssertEqual(base["y"]! - tip["y"]!, stroke.path!.boundingBox.height, accuracy: 0.5)
        let normalized = points.map {
          [Double($0.x - points[1].x) + tip["x"]!, Double($0.y - points[1].y) + tip["y"]!]
        }
        let sorted = normalized[0][0] < normalized[2][0] ? normalized : normalized.reversed()
        let vertices = Array(sorted)
        assertFields(
          vector["expectedOutcome"] as! [String: Any],
          actual: [
            "strokedSegments": [[vertices[0], vertices[1]], [vertices[1], vertices[2]]],
            "baseStroked": closed,
          ], path: vector["id"] as! String)
      }
    } catch {
      await scene.stop()
      throw error
    }
    await scene.stop()
  }
}
