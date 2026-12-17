import Foundation

extension Notification.Name {
    /// An online Gravity API request (`/visit`, `/choose`, `/event`) answered 2xx; wakes the
    /// offline event queue. Not posted for sdk-sentry, WRIMP/engagement or queued deliveries.
    static let gravitySDKRequestSucceeded = Notification.Name("ai.gravityfield.GravitySDK.requestSucceeded")
}

internal class GravityRepository {

    private let BASE_URL = "https://evs-01.gravityfield.ai/v2"
    private let CHOOSE = "/choose"
    private let VISIT = "/visit"
    private let EVENT = "/event"

    static let instance = GravityRepository()

    private static let TAG = "Repository"

    static let defaultErrorEndpoint = URL(string: "https://sdk-sentry.gravityfield.ai/error")!

    private init() {
        urlSession = Self.makeURLSession()
        limiter = ErrorReportLimiter()
        errorEndpoint = Self.defaultErrorEndpoint
        eventSession = Self.makeEventSession(like: urlSession)
        ownsEventSession = true
        sessionManager = SessionManager(storage: Prefs.shared)
        batchSchedule = PendingChooseBatcher<ChooseBatchRequest, ContentResponse>.defaultSchedule
    }

    /// `errorEndpoint` receives diagnostic reports (tests point it at a loopback server).
    /// `eventSession` carries only `/event`; when nil it is derived from
    /// `urlSession`'s configuration without redirects and owned by this instance.
    internal init(urlSession: URLSession, errorReportLimiter: ErrorReportLimiter = ErrorReportLimiter(),
                  errorEndpoint: URL = GravityRepository.defaultErrorEndpoint,
                  eventSession: URLSession? = nil,
                  batchSchedule: @escaping PendingChooseBatcher<ChooseBatchRequest, ContentResponse>.Scheduler = PendingChooseBatcher<ChooseBatchRequest, ContentResponse>.defaultSchedule,
                  sessionManager: SessionManager = SessionManager(storage: Prefs.shared)) {
        self.urlSession = urlSession
        self.limiter = errorReportLimiter
        self.errorEndpoint = errorEndpoint
        self.eventSession = eventSession ?? Self.makeEventSession(like: urlSession)
        ownsEventSession = eventSession == nil
        self.batchSchedule = batchSchedule
        self.sessionManager = sessionManager
    }

    deinit {
        // A session retains its delegate until invalidated; let in-flight work finish.
        if ownsEventSession { eventSession.finishTasksAndInvalidate() }
    }

    /// Cancels in-flight requests on both sessions and invalidates them.
    internal func invalidateAndCancel() {
        urlSession.invalidateAndCancel()
        eventSession.invalidateAndCancel()
    }

    private let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        return encoder
    }()

    private let jsonDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        return decoder
    }()

    private let deviceUtils = DeviceUtils.shared

    internal let sessionManager: SessionManager

    private var baseUrl: String {
        let config = SdkConfiguration.shared.snapshot
        return config.proxyUrl ?? BASE_URL
    }

    private let urlSession: URLSession
    /// `/event` only: refuses redirects so 3xx reaches the queue as a response.
    /// `/visit`, `/choose`, WRIMP and error reports stay on `urlSession`.
    private let eventSession: URLSession
    private let ownsEventSession: Bool
    private let errorEndpoint: URL
    private let limiterLock = NSLock()
    private var limiter: ErrorReportLimiter
    /// Read once per report so `begin` and `complete` always meet the same limiter.
    private var errorReportLimiter: ErrorReportLimiter {
        limiterLock.lock(); defer { limiterLock.unlock() }
        return limiter
    }

    /// Forgets every report type and the minute budget. Report types are remembered for the
    /// whole process, so tests that count reports on `instance` start from a clean slate.
    internal func resetErrorReportsForTests() {
        limiterLock.lock(); defer { limiterLock.unlock() }
        limiter = ErrorReportLimiter()
    }

    /// Read at every send: the address is a route, never stored with the event.
    internal var eventEndpoint: String {
        let config = SdkConfiguration.shared.snapshot
        return "\(config.proxyUrl ?? BASE_URL)\(EVENT)"
    }

    private static func makeURLSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 5.0
        configuration.timeoutIntervalForResource = 5.0
        return URLSession(configuration: configuration)
    }

    private static func makeEventSession(like session: URLSession) -> URLSession {
        URLSession(configuration: session.configuration, delegate: EventRedirectGuard(), delegateQueue: nil)
    }

    struct VisitConfiguration {
        let section: String
        let apiKey: String
        let proxyUrl: String?
    }

    func visitConfiguration(for sdk: GravitySDK) -> VisitConfiguration {
        .init(section: sdk.section, apiKey: sdk.apiKey, proxyUrl: SdkConfiguration.shared.snapshot.proxyUrl)
    }

    func visit(
        pageContext: PageContext,
        options: Options,
        customerUser: User?,
        identityGeneration: UInt64? = nil,
        raisedIdentity: SessionManager.Snapshot? = nil,
        configuration: VisitConfiguration? = nil
    ) async -> CampaignIdsResponse? {
        let configuration = configuration ?? visitConfiguration(for: GravitySDK.instance)
        do {
            let raised = raisedIdentity ?? sessionManager.snapshot(customUser: customerUser, generation: identityGeneration)
            let identityRequest = try await sessionManager.beginRequest(
                customUser: customerUser, generation: raised.generation, raisedIdentity: raised)
            defer { sessionManager.finish(identityRequest) }
            let requestBody = VisitRequest(
                sec: configuration.section,
                device: deviceUtils.getDevice(),
                type: "screenview",
                user: identityRequest.user,
                ctx: mixPageContextAttributes(pageContext),
                options: options
            )

            let response: CampaignIdsResponse = try await performRequest(
                endpoint: VISIT,
                method: "POST",
                body: requestBody,
                configuration: configuration
            )

            guard saveUserIfNeeded(request: identityRequest, contentResponseUser: response.user) else { return nil }
            try Task.checkCancellation()
            return response
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return nil }
            GravityLogger.e(Self.TAG, "visit failed", error)
            return nil
        }
    }

    /// The queue an event is written to, its generation when the event was raised, and the API
    /// key and section of that queue's SDK instance, so the event stays in the namespace it was
    /// raised for even after another `initialize`.
    struct EventSubmission {
        let queue: OfflineEventQueue
        let generation: UInt64
        let apiKey: String
        let section: String
    }

    func event(
        events: [TriggerEvent],
        raisedAt: Date,
        pageContext: PageContext,
        options: Options,
        customerUser: User?,
        identityGeneration: UInt64? = nil,
        raisedIdentity: SessionManager.Snapshot? = nil,
        submission: EventSubmission? = nil,
        queueIdentity: EventIdentityLifetime.Snapshot? = nil
    ) async -> CampaignIdsResponse? {
        let submission = submission ?? GravitySDK.instance.eventSubmission()
        let queue = submission.queue
        let generation = submission.generation
        let lifetime = queueIdentity ?? queue.identityLifetime.snapshot()
        let raised = raisedIdentity ?? sessionManager.snapshot(customUser: customerUser, generation: identityGeneration)
        var reservation: OfflineEventQueue.Reservation?
        defer {
            if let reservation { Task { await queue.release(reservation) } }
        }
        do {
            try Task.checkCancellation()
            let frozen = EventRequest(
                sec: submission.section,
                device: deviceUtils.getDevice(),
                data: events.map { EventPayload(event: $0, raisedAt: raisedAt) },
                user: raised.user,
                ctx: mixPageContextAttributes(pageContext),
                options: options
            )
            let originalBody = try jsonEncoder.encode(frozen)
            guard let held = await queue.reserve(body: originalBody, generation: generation, identity: lifetime) else { return nil }
            reservation = held
            let identityRequest = try await sessionManager.beginRequest(
                customUser: customerUser, generation: raised.generation, raisedIdentity: raised)
            defer { sessionManager.finish(identityRequest) }
            // Only resolve the owner; never encode the host's event objects again
            // after the session wait. Their serialized raise-time fields are frozen.
            var object = try JSONSerialization.jsonObject(with: originalBody) as? [String: Any] ?? [:]
            let owner = try JSONSerialization.jsonObject(with: jsonEncoder.encode(identityRequest.user))
            let previousOwner = object["user"] as? NSDictionary
            let body: Data
            if previousOwner == owner as? NSDictionary { body = originalBody }
            else {
                object["user"] = owner
                body = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            }
            let liveIdentity = queue.identityLifetime.snapshot()
            guard let delivery = await queue.sendReserved(held, body: body, identity: liveIdentity, sender: { entry in
                guard queue.generationToken() == generation else { throw CancellationError() }
                return try await self.sendQueuedEvent(entry, apiKey: submission.apiKey)
            }), delivery.allowsResponse else { return nil }
            // Delivered whatever the body: an empty or unreadable answer has no campaigns and no
            // user, so no identity is taken from it and the session lease ends with `finish`.
            guard let response = readEventAnswer(delivery.data, queue: queue),
                  saveUserIfNeeded(request: identityRequest, contentResponseUser: response.user) else { return nil }
            try Task.checkCancellation()
            return response
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return nil }
            GravityLogger.e(Self.TAG, "event failed", error)
            return nil
        }
    }

    private let batchSchedule: PendingChooseBatcher<ChooseBatchRequest, ContentResponse>.Scheduler
    private let batcherLock = NSLock()
    private var chooseInstanceID: UUID?
    private var pendingChoose: PendingChooseBatcher<ChooseBatchRequest, ContentResponse>?

    private func chooseBatcher(for configuration: ChooseBatchRequest.Configuration) -> PendingChooseBatcher<ChooseBatchRequest, ContentResponse>? {
        batcherLock.lock()
        defer { batcherLock.unlock() }
        guard chooseInstanceID == nil || configuration.instanceID == chooseInstanceID else { return nil }
        if let pendingChoose { return pendingChoose }
        let next = PendingChooseBatcher<ChooseBatchRequest, ContentResponse>(schedule: batchSchedule) { [weak self] work in
            guard let self else { throw CancellationError() }
            return try await self.executeChooseBatch(work)
        }
        pendingChoose = next
        return next
    }

    var pendingChooseWaiterCount: Int {
        batcherLock.lock()
        let batcher = pendingChoose
        batcherLock.unlock()
        return batcher?.pendingWaiterCount ?? 0
    }

    func invalidatePendingPresentations() {
        batcherLock.lock()
        let batcher = pendingChoose
        batcherLock.unlock()
        batcher?.invalidatePresentations()
    }

    func invalidateChooseInstance(nextInstanceID: UUID? = nil) {
        batcherLock.lock()
        let previous = pendingChoose
        pendingChoose = nil
        chooseInstanceID = nextInstanceID
        batcherLock.unlock()
        previous?.dispose()
    }

    func chooseBySelector(
        selector: String, options: Options, contentSettings: ContentSettings,
        customerUser: User? = nil, pageContext: PageContext,
        identityGeneration: UInt64? = nil, rules: [RtRule]? = nil,
        presentation: Bool = false,
        configuration: ChooseBatchRequest.Configuration? = nil
    ) async -> ContentResponse? {
        await batchedChoose(item: .init(selector: selector, campaignId: nil, option: contentSettings, rules: rules),
            options: options, customerUser: customerUser, pageContext: pageContext,
            identityGeneration: identityGeneration, presentation: presentation, configuration: configuration)
    }

    func chooseByCampaignId(
        campaignId: String, options: Options, contentSettings: ContentSettings,
        customerUser: User? = nil, pageContext: PageContext,
        identityGeneration: UInt64? = nil, rules: [RtRule]? = nil,
        presentation: Bool = false,
        configuration: ChooseBatchRequest.Configuration? = nil
    ) async -> ContentResponse? {
        await batchedChoose(item: .init(selector: nil, campaignId: campaignId, option: contentSettings, rules: rules),
            options: options, customerUser: customerUser, pageContext: pageContext,
            identityGeneration: identityGeneration, presentation: presentation, configuration: configuration)
    }

    func configuration(for sdk: GravitySDK) -> ChooseBatchRequest.Configuration {
        .init(section: sdk.section, apiKey: sdk.apiKey, instanceID: sdk.chooseInstanceID)
    }

    private var chooseConfiguration: ChooseBatchRequest.Configuration { configuration(for: GravitySDK.instance) }

    private func batchedChoose(item: ChooseBatchRequest.Item, options: Options, customerUser: User?,
                               pageContext: PageContext, identityGeneration: UInt64?, presentation: Bool,
                               configuration: ChooseBatchRequest.Configuration?) async -> ContentResponse? {
        let configuration = configuration ?? chooseConfiguration
        guard let batcher = chooseBatcher(for: configuration) else { return nil }
        let generation = identityGeneration ?? sessionManager.generation
        let snapshot = sessionManager.snapshot(customUser: customerUser, generation: generation)
        let input = ChooseBatchRequest(item: item,
            envelope: .init(configuration: configuration, ctx: mixPageContextAttributes(pageContext),
                            options: options, user: snapshot.user, isSessionUser: customerUser == nil),
            snapshot: snapshot, customUser: customerUser, device: deviceUtils.getDevice())
        do {
            try Task.checkCancellation()
            return try await batcher.value(input: input, key: input.dedupKey,
                group: input.groupKey, presentation: presentation,
                isValid: { !presentation || self.sessionManager.isCurrent(generation) })
        } catch is CancellationError { return nil }
        catch {
            if Task.isCancelled || !sessionManager.isCurrent(generation) || (error as? URLError)?.code == .cancelled { return nil }
            let target = item.selector.map { "selector \($0)" } ?? "campaignId \(item.campaignId ?? "")"
            logChooseFailure(error, operation: "choose", target: target)
            return nil
        }
    }

    private struct BatchedContentRequest: Encodable {
        let sec: String
        let device: Device
        let data: [ChooseBatchRequest.Item]
        let user: User
        let ctx: ChooseBatchRequest.Context
        let options: Options
    }

    func executeChooseBatch(_ work: [PendingChooseBatcher<ChooseBatchRequest, ContentResponse>.Work]) async throws -> [ContentResponse] {
        var results = Array(repeating: ContentResponse(), count: work.count)
        let waves = ChooseBatchRequest.waves(work.map { $0.input.item })
        // Starting the first wave before siblings makes it the cold-session owner.
        // Warm waves do not suspend on a session owner and can overlap.
        try await withThrowingTaskGroup(of: [(Int, ContentResponse)].self) { group in
            for wave in waves {
                group.addTask { try await self.executeChooseWave(wave, work: work) }
                if let first = wave.first, work[first].input.customUser == nil,
                   work[first].input.snapshot.user.ses == nil, wave == waves.first {
                    if let initial = try await group.next() {
                        for (index, response) in initial { results[index] = response }
                    }
                }
            }
            for try await responses in group {
                for (index, response) in responses { results[index] = response }
            }
        }
        return results
    }

    private func executeChooseWave(_ indices: [Int], work: [PendingChooseBatcher<ChooseBatchRequest, ContentResponse>.Work]) async throws -> [(Int, ContentResponse)] {
        let task = Task { try await self.sendChooseWave(indices, work: work) }
        let observers = indices.map { index in
            work[index].onInactive {
                if indices.allSatisfy({ !work[$0].isActive() }) { task.cancel() }
            }
        }
        defer { observers.forEach { $0() } }
        return try await withTaskCancellationHandler(operation: {
            do { return try await task.value }
            catch {
                if indices.allSatisfy({ !work[$0].isActive() }) { return [] }
                throw error
            }
        }, onCancel: { task.cancel() })
    }

    private func sendChooseWave(_ indices: [Int], work: [PendingChooseBatcher<ChooseBatchRequest, ContentResponse>.Work]) async throws -> [(Int, ContentResponse)] {
        let active = indices.filter { work[$0].isActive() }
        guard !active.isEmpty,
              let latest = work.indices.filter({ work[$0].isActive() }).max(by: {
                  work[$0].input.snapshot.generation < work[$1].input.snapshot.generation
              }) else { return [] }
        let input = work[latest].input
        var lease = try await sessionManager.beginRequest(customUser: input.customUser,
            generation: input.snapshot.generation, raisedIdentity: input.snapshot, preserveSnapshot: true)
        defer { sessionManager.finish(lease) }
        try Task.checkCancellation()
        let sending = active.filter { work[$0].isActive() }
        guard !sending.isEmpty else { return [] }
        let body = BatchedContentRequest(sec: input.envelope.configuration.section, device: input.device,
            data: sending.map { work[$0].input.item }, user: lease.user,
            ctx: .init(value: input.envelope.ctx), options: input.envelope.options)
        let response = try await performChoose(body, configuration: input.envelope.configuration,
            onDispatch: { lease = self.sessionManager.dispatched(lease) }, batched: true).data
        try Task.checkCancellation()
        if input.customUser == nil,
           sending.contains(where: { work[$0].isActive() }) {
            var adopted = false
            for index in sending {
                work[index].ifActive {
                    guard !adopted else { return }
                    _ = self.saveUserIfNeeded(request: lease, contentResponseUser: response.user)
                    adopted = true
                }
            }
        }
        let split = ChooseBatchRequest.demultiplex(response, items: body.data)
        return zip(sending, split).map { ($0, $1) }
    }

    private func isChooseConfigurationCurrent(_ configuration: ChooseBatchRequest.Configuration) -> Bool {
        batcherLock.lock()
        defer { batcherLock.unlock() }
        return chooseInstanceID == nil || chooseInstanceID == configuration.instanceID
    }

    private func performChoose<T: Encodable>(_ body: T, configuration: ChooseBatchRequest.Configuration, onDispatch: (() -> Void)? = nil, batched: Bool = false) async throws -> GravityDataResponse<ContentResponse> {
        guard isChooseConfigurationCurrent(configuration) else { throw CancellationError() }
        // The route is read when the request is sent, like every other request.
        let endpoint = "\(baseUrl)\(CHOOSE)"
        guard let url = URL(string: endpoint) else { throw NetworkError.invalidURL(endpoint) }
        let (data, _) = try await makeRequest(url: url, method: "POST", body: body, apiKey: configuration.apiKey, onDispatch: onDispatch)
        return try batched ? ChooseBatchRequest.parseResponse(data) : parseContentResponse(data)
    }

    func chooseByCampaignIdWithDetails(
        campaignId: String,
        options: Options,
        contentSettings: ContentSettings,
        customerUser: User? = nil,
        pageContext: PageContext,
        identityGeneration: UInt64? = nil,
        rules: [RtRule]? = nil,
        configuration: ChooseBatchRequest.Configuration? = nil
    ) async -> GravityDataResponse<ContentResponse>? {
        let configuration = configuration ?? chooseConfiguration
        let generation = identityGeneration ?? sessionManager.generation
        let snapshot = sessionManager.snapshot(customUser: customerUser, generation: generation)
        let context = mixPageContextAttributes(pageContext)
        do {
            var identityRequest = try await sessionManager.beginRequest(
                customUser: customerUser, generation: generation, raisedIdentity: snapshot, preserveSnapshot: true)
            defer { sessionManager.finish(identityRequest) }
            let requestBody = ContentRequest(
                sec: configuration.section,
                device: deviceUtils.getDevice(),
                data: [
                    ByCampaignIdData(
                        campaignId: campaignId,
                        options: contentSettings,
                        rules: rules
                    )
                ],
                user: identityRequest.user,
                ctx: context,
                options: options
            )

            let response = try await performChoose(requestBody, configuration: configuration,
                onDispatch: { identityRequest = self.sessionManager.dispatched(identityRequest) })

            if customerUser == nil {
                _ = saveUserIfNeeded(request: identityRequest, contentResponseUser: response.data.user)
            }
            try Task.checkCancellation()
            return response
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled || !sessionManager.isCurrent(generation) || (error as? URLError)?.code == .cancelled { return nil }
            logChooseFailure(error, operation: "chooseByCampaignIdWithDetails", target: "campaignId \(campaignId)")
            return nil
        }
    }

    func chooseBySelectorWithDetails(
        selector: String,
        options: Options,
        contentSettings: ContentSettings,
        customerUser: User? = nil,
        pageContext: PageContext,
        identityGeneration: UInt64? = nil,
        rules: [RtRule]? = nil,
        configuration: ChooseBatchRequest.Configuration? = nil
    ) async -> GravityDataResponse<ContentResponse>? {
        let configuration = configuration ?? chooseConfiguration
        let generation = identityGeneration ?? sessionManager.generation
        let snapshot = sessionManager.snapshot(customUser: customerUser, generation: generation)
        let context = mixPageContextAttributes(pageContext)
        do {
            var identityRequest = try await sessionManager.beginRequest(
                customUser: customerUser, generation: generation, raisedIdentity: snapshot, preserveSnapshot: true)
            defer { sessionManager.finish(identityRequest) }
            let requestBody = ContentRequest(
                sec: configuration.section,
                device: deviceUtils.getDevice(),
                data: [
                    BySelectorData(
                        selector: selector,
                        options: contentSettings,
                        rules: rules
                    )
                ],
                user: identityRequest.user,
                ctx: context,
                options: options
            )

            let response = try await performChoose(requestBody, configuration: configuration,
                onDispatch: { identityRequest = self.sessionManager.dispatched(identityRequest) })

            if customerUser == nil {
                _ = saveUserIfNeeded(request: identityRequest, contentResponseUser: response.data.user)
            }
            try Task.checkCancellation()
            return response
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled || !sessionManager.isCurrent(generation) || (error as? URLError)?.code == .cancelled { return nil }
            logChooseFailure(error, operation: "chooseBySelectorWithDetails", target: "selector \(selector)")
            return nil
        }
    }

    func chooseByGroup(
        group: String,
        options: Options,
        contentSettings: ContentSettings,
        customerUser: User? = nil,
        pageContext: PageContext,
        identityGeneration: UInt64? = nil,
        rules: [RtRule]? = nil,
        configuration: ChooseBatchRequest.Configuration? = nil
    ) async -> ContentResponse? {
        await chooseByGroupWithDetails(group: group, options: options, contentSettings: contentSettings,
            customerUser: customerUser, pageContext: pageContext, identityGeneration: identityGeneration, rules: rules, configuration: configuration)?.data
    }

    func chooseByGroupWithDetails(
        group: String,
        options: Options,
        contentSettings: ContentSettings,
        customerUser: User? = nil,
        pageContext: PageContext,
        identityGeneration: UInt64? = nil,
        rules: [RtRule]? = nil,
        configuration: ChooseBatchRequest.Configuration? = nil
    ) async -> GravityDataResponse<ContentResponse>? {
        let configuration = configuration ?? chooseConfiguration
        let generation = identityGeneration ?? sessionManager.generation
        let snapshot = sessionManager.snapshot(customUser: customerUser, generation: generation)
        let context = mixPageContextAttributes(pageContext)
        do {
            var identityRequest = try await sessionManager.beginRequest(
                customUser: customerUser, generation: generation, raisedIdentity: snapshot, preserveSnapshot: true)
            defer { sessionManager.finish(identityRequest) }
            let requestBody = ContentRequest(
                sec: configuration.section,
                device: deviceUtils.getDevice(),
                data: [
                    ByGroupData(
                        group: group,
                        options: contentSettings,
                        rules: rules
                    )
                ],
                user: identityRequest.user,
                ctx: context,
                options: options
            )

            let response = try await performChoose(requestBody, configuration: configuration,
                onDispatch: { identityRequest = self.sessionManager.dispatched(identityRequest) })

            if customerUser == nil {
                _ = saveUserIfNeeded(request: identityRequest, contentResponseUser: response.data.user)
            }
            try Task.checkCancellation()
            return response
        } catch is CancellationError {
            return nil
        } catch {
            if Task.isCancelled || !sessionManager.isCurrent(generation) || (error as? URLError)?.code == .cancelled { return nil }
            logChooseFailure(error, operation: "chooseByGroup", target: "group \(group)")
            return nil
        }
    }

    /// A missing campaign is an expected lookup result, logged locally without a report.
    private func logChooseFailure(_ error: Error, operation: String, target: String) {
        if case NetworkError.httpError(404, _, _) = error {
            GravityLogger.i(prefix: Self.TAG, "No campaign for \(target) (HTTP 404)")
        } else {
            GravityLogger.e(Self.TAG, "\(operation) failed", error)
        }
    }

    /// Sends every URL; one URL's failure does not cancel the others. Throws the failure worth
    /// reporting (`ReportPolicy.moreReportable`), so a server failure of one URL is not hidden
    /// behind a network failure of another.
    func trackEngagementEvent(urls: [String], apiKey: String? = nil, retry: EngagementRetry = EngagementRetry()) async throws {
        let transport = EngagementTransport(session: urlSession)
        let headers = ["Content-Type": "application/json", "Authorization": "Bearer \(apiKey ?? GravitySDK.instance.apiKey)"]
        var seen: Set<String> = []
        let uniqueURLs = urls.filter { seen.insert($0).inserted }
        let failure: Error? = await withTaskGroup(of: Error?.self) { group in
            for value in uniqueURLs {
                group.addTask {
                    do {
                        try await retry.run {
                            try await transport.send(url: value, headers: headers,
                                                     logRequest: self.logHttpRequest,
                                                     logResponse: { self.logHttpResponse(response: $0, data: $1, method: "GET") })
                        }
                        return nil
                    } catch { return error }
                }
            }
            var failure: Error?
            for await error in group {
                if let error { failure = ReportPolicy.moreReportable(failure, error) }
            }
            return failure
        }
        if let failure { throw failure }
    }

    /// VisibleImpressionDelivery owns retries and pacing; each call is one GET only.
    func trackVisibleImpressionAttempt(url: String, apiKey: String) async throws {
        let headers = ["Content-Type": "application/json", "Authorization": "Bearer \(apiKey)"]
        try await EngagementTransport(session: urlSession).send(url: url, headers: headers,
            logRequest: logHttpRequest, logResponse: { self.logHttpResponse(response: $0, data: $1, method: "GET") })
    }

    /// Sends one diagnostic report to sdk-sentry, subject to `ErrorReportLimiter`: at most one
    /// delivered report per type per launch, ten attempts per minute. A transport failure,
    /// cancellation, 3xx, 408, 429 or 5xx frees the type for a later retry; any other 4xx keeps it taken.
    func sendErrorMessage(
        message: String,
        stacktrace: String,
        level: LogMessageLevel = .error,
        extra: [String: String] = [:]
    ) async {
        guard SdkConfiguration.shared.snapshot.errorReportingEnabled else { return }
        let limiter = errorReportLimiter
        guard !Task.isCancelled,
              let permit = limiter.begin(message: message, stacktrace: stacktrace) else { return }
        var outcome = ReportOutcome.retryable
        defer { limiter.complete(permit, outcome: outcome) }
        let customerUser = GravitySDK.instance.user
        let cached = sessionManager.cachedUser(customUser: nil)
        // SessionManager owns the current device identity, including reset/restore.
        // Never resurrect stale storage or substitute the host's custom user id.
        let uid = [cached.uid].compactMap { $0 }.first { !$0.isEmpty }
            ?? deviceUtils.getDeviceId()
        let ses = [cached.ses, customerUser?.ses].compactMap { $0 }
            .first { !$0.isEmpty } ?? "no-session"
        let sec = GravitySDK.instance.section

        let logMessage = LogMessage(
            message: message,
            level: level,
            sec: sec,
            uid: uid,
            ses: ses,
            sdkVersion: GravitySDKInfo.version,
            platform: deviceUtils.getPlatformVersion(),
            stacktrace: stacktrace,
            extra: extra
        )

        do {
            try await performRequest(url: errorEndpoint, method: "POST", body: logMessage, authorized: false)
            outcome = .delivered
        } catch {
            if case NetworkError.httpError(let status, _, _) = error { outcome = Self.reportOutcome(forStatus: status) }
            GravityLogger.e(Self.TAG, "sendErrorMessage failed: \(error)", sendToBack: false)
        }
    }

    /// Logs and sends one event queue report. The type is `[EventQueue] <message>` (a TLS failure
    /// shares `[Network.tls]` with every other request), and a status in the message counts as
    /// its class, so each type is admitted at most once per launch however many entries or
    /// which status it covers; an undelivered report may be repeated on a later occurrence.
    /// No address, body or error text is attached. Returns the background send.
    @discardableResult
    func reportEventQueue(_ report: QueueReport) -> Task<Void, Never>? {
        let diagnostic = report.diagnostic
        let extra = diagnostic.extra
        let local = extra.isEmpty ? diagnostic.text
            : diagnostic.text + " " + extra.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        if diagnostic.level == .error { GravityLogger.e(diagnostic.prefix, local, sendToBack: false) }
        else { GravityLogger.w(diagnostic.prefix, local, sendToBack: false) }
        let message = diagnostic.message
        let level = diagnostic.level
        let values = extra
        return Task { await self.sendErrorMessage(message: message, stacktrace: "", level: level, extra: values) }
    }

    /// sdk-sentry refuses a 4xx other than 408/429 again on retry, so its type stays taken.
    static func reportOutcome(forStatus status: Int) -> ReportOutcome {
        switch status {
        case 200...299: return .delivered
        case 408, 429: return .retryable
        case 400...499: return .final
        default: return .retryable
        }
    }

    func userForRequest(_ customerUser: User?) -> User {
        sessionManager.cachedUser(customUser: customerUser)
    }

    /// Sends one `/event` body to the address current at send time. Every HTTP
    /// status is returned; only transport failure, cancellation and an invalid
    /// address throw. Only a 2xx announces recovery, and only when asked: an online
    /// `/event` does, a queued delivery does not (the queue paces itself).
    func sendQueuedEvent(_ entry: OfflineEventQueue.Entry, apiKey: String, notifyRecovery: Bool = true) async throws -> EventDeliveryResponse {
        try Task.checkCancellation()
        let endpoint = eventEndpoint
        guard let url = URL(string: endpoint),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else {
            throw NetworkError.invalidURL(endpoint)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = entry.body
        logHttpRequest(request: request)
        let data: Data
        let response: URLResponse
        do { (data, response) = try await eventSession.data(for: request) }
        catch let error as URLError {
            throw NetworkError.transportFailure(error, method: "POST", url: endpoint)
        }
        guard let response = response as? HTTPURLResponse else { throw NetworkError.invalidResponse }
        logHttpResponse(response: response, data: data, method: "POST")
        let delivery = EventDeliveryResponse(response, body: data)
        if delivery.isSuccess && notifyRecovery { NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil) }
        return delivery
    }

    /// The answer to a delivered `/event` (any 2xx, whatever its `Content-Type`). Malformed
    /// campaign entries are skipped locally; valid campaigns and user/session remain readable. Nil when
    /// the body is empty or blank (a 204), without a report, or when it cannot be read (not
    /// JSON, not an object, a field of the wrong type), with a `.unreadableResponse` warning
    /// at most once per launch; an undelivered warning may repeat. It carries only the body's
    /// length and the decoding error type.
    private func readEventAnswer(_ data: Data, queue: OfflineEventQueue) -> CampaignIdsResponse? {
        guard data.contains(where: { !Self.jsonWhitespace.contains($0) }) else { return nil }
        do { return try jsonDecoder.decode(CampaignIdsResponse.self, from: data) }
        catch {
            queue.reportUnreadableResponse(length: data.count, error: Self.decodingFailureName(error))
            return nil
        }
    }

    private static let jsonWhitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]

    /// `DecodingError.<case>` without its context (which can quote the body), or the error type.
    static func decodingFailureName(_ error: Error) -> String {
        guard let decoding = error as? DecodingError else { return failureDescription(response: nil, error: error) }
        switch decoding {
        case .typeMismatch: return "DecodingError.typeMismatch"
        case .valueNotFound: return "DecodingError.valueNotFound"
        case .keyNotFound: return "DecodingError.keyNotFound"
        case .dataCorrupted: return "DecodingError.dataCorrupted"
        @unknown default: return "DecodingError"
        }
    }

    func sendDeferredEvent(_ entry: OfflineEventQueue.Entry, apiKey: String, queue: OfflineEventQueue) async throws -> EventDeliveryResponse {
        try Task.checkCancellation()
        let generation = queue.generationToken()
        // A stored body that is not a JSON object cannot be sent: the queue drops it as damaged.
        guard var body = (try? JSONSerialization.jsonObject(with: entry.body)) as? [String: Any] else { throw OfflineEventQueue.DamagedEntry() }
        let user = body["user"] as? [String: Any] ?? [:]
        let session = sessionManager.snapshot(customUser: nil)
        let lifetime = queue.identityLifetime.snapshot()
        func sameOwner() -> Bool {
            sessionManager.isCurrent(session.generation) && queue.generationToken() == generation
                && queue.identityLifetime.matches(entry.identityLifetime, process: lifetime.processToken)
        }
        var lease: SessionManager.Request?
        defer { if let lease { sessionManager.finish(lease) } }
        let resolved: OfflineEventQueue.Entry
        do {
            var proposed = entry.body
            if !(user["custom"] is String || user["uid"] is String), entry.finalAnonymous != true,
               await queue.allowsBinding(entry) {
                let request = try await sessionManager.beginRequest(customUser: nil,
                    generation: session.generation, raisedIdentity: session)
                lease = request
                if sameOwner() {
                    body["user"] = try JSONSerialization.jsonObject(with: jsonEncoder.encode(request.user))
                    proposed = try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys])
                }
            }
            guard let value = try await queue.resolveBody(id: entry.id, body: proposed, generation: generation) else {
                throw CancellationError()
            }
            resolved = value
        } catch {
            // Row 17: nothing went on the wire (session or body binding failed): not an attempt.
            if ReportPolicy.isCancellation(error) { throw error }
            throw EventNotSent(cause: error)
        }
        try Task.checkCancellation()
        let delivery = try await sendQueuedEvent(resolved, apiKey: apiKey, notifyRecovery: false)
        // Any 2xx is a delivery. Only an answer read whole may set up the session it was opening;
        // an empty or unreadable one sets nothing, and the lease ends with `finish` either way.
        if delivery.isSuccess, let answer = readEventAnswer(delivery.body, queue: queue),
           let lease, sameOwner(), resolved.finalAnonymous != true {
            _ = saveUserIfNeeded(request: lease, contentResponseUser: answer.user)
        }
        // Queued campaigns never enter the presentation pipeline.
        return delivery
    }

    private func mixPageContextAttributes(_ pageContext: PageContext)
        -> PageContext
    {
        var attributes = pageContext.attributes
        attributes.merge(DeviceUtils.shared.contextAttributes) { current, _ in
            current
        }
        return PageContext(
            type: pageContext.type,
            data: pageContext.data,
            location: pageContext.location,
            lng: pageContext.lng,
            pageNumber: pageContext.pageNumber,
            referrer: pageContext.referrer,
            utm: pageContext.utm,
            attributes: attributes
        )
    }

    private func saveUserIfNeeded(request: SessionManager.Request, contentResponseUser: User?) -> Bool {
        do { try sessionManager.accept(contentResponseUser, for: request) }
        catch {
            GravityLogger.e(Self.TAG, "Server UID is available in memory but could not be stored: \(error)", sendToBack: false)
        }
        return sessionManager.isCurrent(request.generation)
    }

    private func performRequest<T: Decodable>(
        endpoint: String,
        method: String,
        body: Encodable? = nil,
        authorized: Bool = true,
        configuration: VisitConfiguration
    ) async throws -> T {
        let urlString = "\(configuration.proxyUrl ?? BASE_URL)\(endpoint)"
        guard let url = URL(string: urlString) else {
            throw NetworkError.invalidURL(urlString)
        }
        return try await performRequest(url: url, method: method, body: body, authorized: authorized, apiKey: configuration.apiKey)
    }

    private func performRequest<T: Decodable>(
        url: URL,
        method: String,
        body: Encodable? = nil,
        authorized: Bool = true,
        apiKey: String? = nil
    ) async throws -> T {
        let (data, response) = try await makeRequest(url: url, method: method, body: body, authorized: authorized, apiKey: apiKey)
        
        do {
            return try jsonDecoder.decode(T.self, from: data)
        } catch {
            throw NetworkError.decodingError(error)
        }
    }

    private func performRequest(
        url: URL,
        method: String,
        body: Encodable? = nil,
        authorized: Bool = true
    ) async throws {
        _ = try await makeRequest(url: url, method: method, body: body, authorized: authorized)
    }

    private func makeRequest(
        url: URL,
        method: String,
        body: Encodable? = nil,
        authorized: Bool = true,
        apiKey: String? = nil,
        onDispatch: (() -> Void)? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if authorized {
            request.setValue("Bearer \(apiKey ?? GravitySDK.instance.apiKey)", forHTTPHeaderField: "Authorization")
        }

        if let body = body {
            do {
                request.httpBody = try jsonEncoder.encode(body)
            } catch {
                throw NetworkError.encodingError(error)
            }
        }

        logHttpRequest(request: request)

        let data: Data
        let response: URLResponse
        try Task.checkCancellation()
        onDispatch?()
        do { (data, response) = try await urlSession.data(for: request) }
        catch let error as URLError {
            throw NetworkError.transportFailure(error, method: method, url: url.absoluteString)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        logHttpResponse(response: httpResponse, data: data, method: method)

        guard (200...299).contains(httpResponse.statusCode) else {
            throw NetworkError.httpError(statusCode: httpResponse.statusCode, method: method, url: url.absoluteString)
        }

        // Only a Gravity API answer (/visit, /choose) wakes the event queue. A sdk-sentry 2xx
        // (`authorized == false`) must not: a report about a failure would lift the network
        // pause and resend at once, which fails and reports again.
        if authorized { NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil) }
        return (data, httpResponse)
    }

    private func logHttpRequest(request: URLRequest) {
        let endpoint = ReportSanitizer.sanitizeUrls(request.url?.absoluteString ?? "nil")
        GravityLogger.d(prefix: "HTTP", "REQUEST: \(endpoint)\nMETHOD: \(request.httpMethod ?? "nil")")
    }

    private func logHttpResponse(response: HTTPURLResponse, data: Data, method: String) {
        let endpoint = ReportSanitizer.sanitizeUrls(response.url?.absoluteString ?? "nil")
        GravityLogger.d(prefix: "HTTP", "RESPONSE: \(response.statusCode)\nMETHOD: \(method)\nFROM: \(endpoint)")
    }

    private struct VisitRequest: Encodable {
        let sec: String
        let device: Device
        let type: String
        let user: User
        let ctx: PageContext
        let options: Options
    }

    private struct EventRequest: Encodable {
        let sec: String
        let device: Device
        let data: [EventPayload]
        let user: User
        let ctx: PageContext
        let options: Options
    }

    private struct ContentRequest<T: ContentRequestData>: Encodable {
        let sec: String
        let device: Device
        let data: [T]
        let user: User
        let ctx: PageContext
        let options: Options
        private enum CodingKeys: String, CodingKey { case sec, device, data, user, ctx, options }
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(sec, forKey: .sec)
            try container.encode(device, forKey: .device)
            try container.encode(data, forKey: .data)
            try container.encode(user, forKey: .user)
            try container.encode(ChooseBatchRequest.Context(value: ctx), forKey: .ctx)
            try container.encode(options, forKey: .options)
        }
    }

    private protocol ContentRequestData: Encodable {}

    private struct ByCampaignIdData: ContentRequestData {
        let campaignId: String
        let options: ContentSettings
        let rules: [RtRule]?

        enum CodingKeys: String, CodingKey {
            case campaignId
            case options = "option"
            case rules
        }
    }

    private struct BySelectorData: ContentRequestData {
        let selector: String
        let options: ContentSettings
        let rules: [RtRule]?

        enum CodingKeys: String, CodingKey {
            case selector
            case options = "option"
            case rules
        }
    }

    private struct ByGroupData: ContentRequestData {
        let group: String
        let options: ContentSettings
        let rules: [RtRule]?

        enum CodingKeys: String, CodingKey {
            case group
            case options = "option"
            case rules
        }
    }
}

/// Decodes a /choose answer into the model and the raw JSON of the same bytes.
func parseContentResponse(_ data: Data) throws -> GravityDataResponse<ContentResponse> {
    do {
        let decoder = try FormDecoding.decoder(for: data)
        return GravityDataResponse(
            data: try decoder.decode(ContentResponse.self, from: data),
            json: try decoder.decode(JSONValue.self, from: data)
        )
    } catch {
        throw NetworkError.decodingError(error)
    }
}
