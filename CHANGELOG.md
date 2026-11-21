# Changelog

## Unreleased

- Persist event requests before delivery, keeping their known user, session and event time across retries; retain up to 500 entries for seven days by default.
- Add queue settings and async flush, clear and pending-count controls; retry network failures and HTTP 408/429/5xx on recovery with bounded backoff. Modal visible impressions keep their existing durable store.
- Preserve main’s live-event session behavior. Queued anonymous events can open or join their unchanged device session; events after reset, restore or a custom-user change stay anonymous and cannot replace the current user. Queued responses never show campaigns.
- Send queued events to the proxy URL current at send time instead of the address stored when they were queued; `/event` requests no longer follow HTTP redirects, so a 3xx reaches the queue instead of being replayed as GET.
- Send each SDK diagnostic report type to sdk-sentry at most once per launch instead of once per minute: the type ignores ids, numbers and the stack trace and keeps only the HTTP status class (`-> 5xx`, `HTTP 4xx`); a report refused by sdk-sentry with a 4xx other than 408/429 is not resent, and the limit of ten reports per minute still applies.
- Stop sending network failures (no connection, timeout, dropped connection, DNS, refused connection, generic SSL error) and HTTP 499 to sdk-sentry, and treat 404 on `/choose` as a campaign miss without a report; a certificate failure sends one `[Network.tls] TLS handshake failed` warning per launch. Bad or unsupported URLs, ATS refusals and unreadable responses are still reported. One failure gives one report: visible-impression and engagement failures are classified by their cause, and a server failure is not hidden behind later network retries.
- Resume the event queue early only after a successful online `/visit`, `/choose` or `/event` request: a report accepted by sdk-sentry, a visible impression or engagement request and a queued delivery no longer wake it, so a failure report cannot trigger an immediate resend and background impressions do not empty the queue without its pace.
- Classify each queued `/event` outcome: network failures, TLS failures and HTTP 499 are network; 408, 5xx and 429 are server errors; 429 or 503 with a usable `Retry-After` (delay seconds or a future HTTP date in IMF-fixdate, RFC 850 or asctime format, first usable value of a repeated header, clamped to 1 s–1 h) waits that long; 3xx, 401, 403, 404, 407 and redirect failures are configuration; other 4xx reject the event; an invalid event address, a non-HTTP response or an unexpected status is a local failure.
- Stop reporting each failed queued `/event` attempt (there is no "event failed (queued)" report any more): network failures are not reported, a TLS failure is the shared `[Network.tls]` warning, and a local or storage failure is reported by its error type only. Dropped entries go out as one `[EventQueue] Event queue dropped entries: <reason>` warning per reason (`expired`, `overflow`, `retry budget`, `HTTP <status>`) with the count and up to five distinct failure descriptions, once per pass instead of once per entry. Queue reports never carry a response body or error text.
- Keep the readable part of a damaged event queue: a damaged entry or file is skipped and reported once per launch as one `[EventQueue]` error with the number of lost entries, entries written by a newer SDK stay on disk untouched until `clearQueue`, and a failed disk write no longer stops delivery (a failed read is retried with a backoff). Creation times in the future are clamped to now, and events queued while the device clock was not yet set (before 2026) get the time the clock is first set, so a clock sync neither expires nor holds them. Queue files of other API keys or sections are deleted once their last change is older than the queue's maximum age.
- Separate the event queue's network and server pauses. A network failure (TLS included) waits 5 s, 15 s, 45 s, 2 min, 5 min, then 15 min (±20 %) and is not counted; a server failure (408, 429, 5xx) or a local failure such as an invalid proxy URL counts an attempt and waits 5 s up to 30 min. A queued event is dropped only after 10 counted attempts and 24 hours since its first one, measured once the device clock is set, and an invalid proxy URL no longer deletes it. Pauses run on a monotonic clock that ignores wall clock changes and live in memory only, so a restart may try once more. A successful online `/visit`, `/choose` or `/event`, a restored network and the return to the foreground end a network pause only; `flushQueue` ends a network or server pause; a delivery from the queue restarts the backoff. An online `/event` that fails on the server is its first attempt and sends one `[EventQueue]` server warning per incident; a failure before the request is sent (the event could not be prepared) is not an attempt.
- Wait exactly as long as a `Retry-After` asks (429 or 503) without counting an attempt, with one `[EventQueue]` warning per incident; `flushQueue` does not cut that wait short. HTTP 401, 403, 404, 407 and 3xx on `/event` pause the whole queue for 1 min, 2 min, 5 min, 15 min, 30 min, then 1 h, keep the event (also an online one) without counting it, and send one `[EventQueue] Event queue paused` error per launch; an event sent without the queue reports `Event delivery refused by configuration` instead. The configuration pause ends after `initialize` with another API key or section (a repeated `initialize` with the same ones keeps it), a new or removed `proxyUrl`, `flushQueue` or its timer; a refusal of a request sent before the key or proxy URL changed sets no pause. A new or removed `proxyUrl` also ends a network pause; server and `Retry-After` pauses stay. With the queue disabled, `flushQueue` sends nothing and ends no pause; a settings change ends only a network pause.
- `initialize` keeps the proxy URL set with `setOptions`: requests no longer go to the Gravity API directly after a re-initialize. `setOptions(proxyUrl: nil)` still removes the proxy, as in 1.3.1.
- `OfflineQueueSettings(enabled:maxEntries:maxAge:)` throws `OfflineQueueError.invalidSettings` when `maxEntries` is not positive or `maxAge` is not a positive finite number, instead of clamping; `OfflineQueueSettings()` keeps the defaults without `try`. `maxAge: 0` no longer means "online only": use `enabled: false`.
- `clearQueue` drops the queued events of every API key and section, not only the current one, entries written by a newer SDK included, while `pendingDeliveries` still counts the current one; it ends a network or configuration pause but keeps a server or `Retry-After` pause with its backoff step, so queued events are retried only after it ends, and it leaves a pending modal visible impression (WRIMP) and its 24-hour campaign protection in place. Every queue is tried even when one cannot be cleared, and that failure is then thrown.
- Do not write `/event` bodies over 64 KB (65 536 bytes of UTF-8 JSON) to the queue: such an event is sent online once, without retries, with one `[EventQueue] Event too large to persist` warning per launch; an event that binding the user makes larger than that is sent bound while the queue keeps the body it stored. When the queue file cannot be written, the event is sent online once and, if that fails with a network, server, `Retry-After`, configuration or local error, written once more (not after `clearQueue` or with the queue disabled meanwhile); a failed write is one error per launch, and while the storage backs off after a failure a new event is sent before the disk is tried, so a delivered one never touches it. A delivered event whose removal from the queue file fails is one warning per launch and is not sent again in this process.
- Treat any 2xx answer to `/event` as delivered, whatever its body or `Content-Type`, online and from the queue: an empty answer (such as 204) is accepted silently, and an answer that cannot be read whole has no campaigns, sets no user or session and sends one `[EventQueue] Event response unreadable` warning per launch with only its length and decoding error type, instead of a `[Repository] event failed` error. Unreadable `/visit` and `/choose` answers are reported as before.
- Send queued events at most 5 per second (one every 200 ms within a pass), so `flushQueue` on a full queue of 500 takes about 100 s; online events are not paced, and the wait is not a pause. In the background (from `didEnterBackground` until `willEnterForeground` or `didBecomeActive`; an app launched in the background by a push or background fetch starts there) the queue runs no timers and each flush or wake-up sends one event; a pause keeps running and, back in the foreground, the queue waits only for what is left of it. Pauses run on `CLOCK_MONOTONIC`, which keeps counting while the device sleeps. Without `UIApplication` (an app extension) the queue behaves as in the foreground.

## 1.3.1

- Show one in-app at a time: automatic presentation skips a modal, fullscreen or bottom sheet while another controller is presented over the screen, as in 1.2.0, and skips a snackbar while a controller is presented or any SDK in-app is open; a visible snackbar does not block a modal, fullscreen or bottom sheet.

## 1.3.0

- Expose the chosen campaign’s `delayTime` in NoShow responses and load callbacks for host-owned waiting and rendering; accept fractional numbers and numeric strings (truncated toward zero; decimal strings retain exact precision) for campaign priorities and delays; invalid values are ignored and no longer fail the whole /visit or /event response.
- Prevent auto-show crashes on negative or very large integer campaign delays; negative delays mean no wait and large delays saturate to the maximum supported sleep; delayed auto-show stops when the screen, user or presentation lock changes, releasing its reservation.

### Choose requests

- Send content settings under `option` in all choose requests.
- Add recommendation rules (`RtRule`, `RtRuleCondition`, `RtRuleArgument`) as an optional `rules` parameter of `getContentBySelector`, `getContentByCampaignId`, `getContentByGroupSelector`, their `WithDetails` variants and the inline placements, sent in the request item's `rules` field as in Flutter; changing `rules` on a placement reloads its content.

### Error reports

- Keep HTTP diagnostics to method, sanitized endpoint and status; omit request and response bodies and header values.
- Redact complete Authorization, Proxy-Authorization and X-Authorization values to the end of the line in free-text messages, stack traces and diagnostic fields; preserve following lines.
- Keep surrounding diagnostics and useful encoded endpoint paths while stripping URL credentials, queries and fragments from generic schemes, URLs nested after opaque prefixes, JSON/partially encoded slash forms and malformed credential ports in linear passes; preserve following prose and exempt only syntactically valid bracketed IPv6 addresses.
- Deduplicate sanitized diagnostics with stable transport codes and endpoints.
- Bound backend error reports to ten attempts per rolling minute and suppress identical message/stack reports for a minute after successful delivery; allow failed sends to retry within the budget.
- Keep error reports usable before session initialization and preserve the current device identity.

### Products grid and presentation

- Send modal, fullscreen and bottom-sheet impressions once per showing, including when the host covers and uncovers the view.
- Wait for modal dismissal before opening the next step; cancel stale transitions when the user, presentation state or foreground activity changes.
- Replace the current modal, fullscreen or bottom sheet with the next `open_step` step regardless of `closeOnClick`, matching Flutter; the replaced step sends no close, the showing keeps one visible impression, and one close is tracked when the last step closes.
- Ignore non-finite dimensions in server styles to prevent invalid layout and product-row rendering crashes.
- Send close tracking once when modal, fullscreen or bottom-sheet close buttons also trigger the configured dismissal action.
- Omit modal, fullscreen and bottom-sheet close tracking before the first confirmed content frame, including external UIKit removal.
- Track modal, fullscreen and bottom-sheet close once when their UIKit host is removed outside `dismissInApp`, preserving SDK dismissal completions.
- Present a different campaign above an open modal, fullscreen or bottom sheet instead of skipping it; a new opening of a campaign whose in-app is still open is skipped, and `dismissInApp` for a lower in-app also closes those stacked above it, tracking each close once.
- Add product grids with public `GridSettings`, `Style.gridSettings` and a `gridSettings` parameter in `Style.init`; fall back to legacy `gridColumns` parsed as numeric or `px` dimensions, validating 1–12 before truncating fractional values; use 2 columns and spacing 8 by default.
- Render square grid cards with `style.padding` and 1–12 columns; invalid settings fall back to valid `gridColumns`, otherwise 2.
- Accept numeric and `px` strings for dimensions of all elements, including size, padding, margin and corner radius.
- Send grid product impressions once per slot after at least half of the card is visible inside the scroll viewport.
- Scroll tall fullscreen and bottom-sheet content within the actual host bounds while preserving sheet drag dismissal.
- Allow all fullscreen content to extend beneath the home indicator, matching Flutter.
- Render nothing for product rows and grids without products, including their margin, padding and background, when the products object or its slots are missing or empty.
- Drag a bottom sheet down from the top of its content without bouncing the nested scroll view.

### User identity

- Add `getUserId` and `setUserIdListener` to read and observe the server user ID.
- Add `resetUser`, `restoreUserId` and `GravityUserIdError` for explicit identity changes and storage failures.
- Discard previous-user content after identity changes; reload pending or empty inline content when the page context changes while retaining loads during navigation.
- Preserve user ID listeners across SDK initialization; reset clears the in-memory identity even if storage removal fails.

### Headless campaign fetching

- Add async `trackViewNoShow` and `triggerEventNoShow` to return campaign content and raw JSON without opening UI or sending client impression events; candidates are tried by descending priority.
- Add `isFetchContentOnTrack` and `staleContentTimeout` to control NoShow fetching before or after initialization. Settings survive reinitialization, timeout updates affect in-flight requests, and host request options are passed unchanged. Each content candidate uses the current options and content settings.

### Snackbar presentation

- Remove snackbars dismissed before their first visible frame without impression or close tracking; keep successful dismissal results and completion after removal.
- Pause snackbar and modal impression visibility behind presented controllers or opaque covering views; resume after the content is exposed.
- Keep attached snackbar and modal impressions valid across normal server UID updates and bind durable delivery to the identity scope at visibility confirmation.
- Discard pending modal visible impressions after `setUser`, `resetUser` or `restoreUserId` changes the opening identity.
- Track snackbar visible impressions through the durable outbox after half the content stays visible for one active second; send one impression per showing and avoid duplicate close tracking.

## 1.2.0

- Add `getContentBySelectorWithDetails` and `getContentByCampaignIdWithDetails`: the model plus the raw JSON of the same response
- Add `CampaignContent.rawVariables` and key access on `Variables` for keys with no typed counterpart
- Add `customProps` and `eventTime` to all trigger events; `CustomEvent` also gets `cuid`, `cuidType` and `cart`
- Events without `eventTime` are sent with the time `triggerEvent` was called
- Count modal, fullscreen and bottom-sheet visible impressions on the first confirmed content frame while active, with one WRIMP per opening across fast explicit close and step transitions.
- Persist modal WRIMP URLs and stable user identity scope before sending; retain campaign protection through offline close/restart, retry on network restoration, and release after server acknowledgement.
- Limit local modal re-open protection to 24 hours from the persisted show timestamp (also during active sends), ending sooner on HTTP 2xx/permanent drop; continue original WRIMP delivery independently for up to 7 days across restart/network restoration, including for no-limit/every-page-view campaigns.
- Keep at most 256 openings/1 MiB per API-key/section by evicting oldest events to retain a fresh WRIMP; reject only a single opening exceeding 1 MiB. Drop permanent HTTP/URL failures without treating them as acknowledgements.
- Clean orphaned queue/quarantine namespace files older than the 7-day delivery TTL with a bounded mtime sweep; route store diagnostics through GravityLogger and the host logListener without backend error reports.
- Stop modal visibility detection after one attempt even when WRIMP is absent or persistence fails; preserve the appearance callback/custom action and log locally once.
- Remove unused full User snapshots/host attributes from the outbox, migrate existing records and sanitize quarantine data; preserve original URL attribution and stable user isolation.
- Preserve the bounded 60-second presentation fence after closing an appeared modal with no WRIMP URL or failed persistence; explicit close remains valid after the app becomes inactive.
- Use capped exponential delivery backoff (30 seconds to 15 minutes), resetting on new events and network restoration.
- Move startup restore, first-frame persistence and namespace cleanup off the UI thread; establish memory protection before dismissal and persist before sending. Automatic presentation awaits initial restore asynchronously before deciding protection, avoiding skipped first campaigns on a slow cold start; waits are cancellable and bounded to 5 seconds with a local timeout diagnostic.
- Modal ContentVisibleImpressionEvent callbacks and custom onVisible actions follow the result of background persistence and may arrive after UI dismissal.
- Recover valid queue records by atomically rewriting corrupt files without redundant quarantine copies; remove legacy quarantine files on load, preserve temporarily unreadable files, and exclude the queue from device backups.
- Emit modal visibility callbacks and custom onVisible actions once for the initial step of an opening; OPEN_STEP no longer emits per-step visibility notifications. Custom onVisible actions now run alongside WRIMP rather than replacing it, retaining their existing best-effort delivery.

## 1.1.0

- Send all content requests on behalf of the user set via `setUser`, preserving the automatic request user snapshot.

- Default missing follow_url type to browser.
- Render button borders from outlineColor and preserve disabled/pressed styling.
- Fix parsing of `#RRGGBB` colors; `#RRGGBBAA` keeps alpha last. Invalid colors resolve to no color.

- Prevent duplicate automatic in-app presentations while a campaign is being prepared, displayed, or awaiting visible-impression acknowledgement.
- Retry transient visible-impression delivery failures; acknowledge visibility only after successful delivery.
- Combine asynchronous preparation with presentation reservations, rejecting stale screens, users, cancelled tasks, and presentation locks before mounting UI.
- Load demo credentials from local configuration instead of committing them.

- Add `dismissInApp(contentId:completion:)` for targeted dismissal from the existing ProductViewBuilder; navigate after dismissal and track close once.

- Add optional asynchronous in-app preparation, deadline and per-content skip.
- Preserve original product slots and tracking when filtering review prompts.
- Revalidate presentation after preparation and invalidate pending work on user changes or presentation lock.
- Add a purchase-review integration example and regression tests.
- Extract `ReviewPromptIntegration.recommendedContent(for:campaign:)` so the eligibility-filtering logic is directly callable, and add a demo "Review Prompt Test Console" screen with scenario checks and a live recommendations preview.
- Wire the demo app's `GravitySDK.initialize` to a shared `ReviewPromptCoordinator`, and point the test console at the real test campaign `6acdfec314d8e893950c5402` (selector `ios-review`, trigger "Page load" / Search page): one button calls `getContentBySelector` directly and renders the filtered products with the real `productViewBuilder` (since `getContentBySelector` never displays anything itself), another runs the matching `trackView` trigger through the full automatic/`inAppPreparation` pipeline — which competes by priority with any other campaign on the same trigger.
- Extract `GravitySDK.resolvedContent(_:_:preparation:)` — the no-handler-passthrough / delegate-to-`InAppPreparation.prepare` decision `prepareAndShowBackendContent` makes — so it's directly unit-testable; add regression tests for invalid/boundary timeouts, a slow handler hitting its own timeout, and a user/screen change that invalidates the presentation revision while preparation is still in flight.
- Add `InAppPreparationTests.testPreparationWaitsForTheClientsBatchCheckBeforeResolving`: a client integrating the SDK does one batch eligibility check for every SKU, and `prepare()` must not resolve before that check actually completes (proven with a manually-resumed continuation, not a sleep-based guess) — whatever survives keeps its original order and tracking.
- Turn the demo's "ios-review" integration into a real, working feature instead of a stub: `DemoReviewEligibilityAPI` now does a genuine batch lookup against a new `UserDefaults`-backed `ReviewStatusStore` (no more "approve everyone"), and tapping "Оставить отзыв" opens a real `ReviewFormView` whose submission persists the status — so a reviewed SKU is actually excluded from the campaign on every later show, including after relaunch. Test console gets a "Сбросить статус отзывов" control to re-test the flow.
- Fix: the "Получить и показать по selector" preview rendered the real `ProductViewBuilder`, whose button only opens the review screen after `dismissInApp` succeeds — but that preview has no live SDK-presented in-app to dismiss, so it always returned `false` and the form never opened. Added `ReviewPromptCoordinator.reviewFromPreview`, which sends the real click tracking but opens the review screen directly for this preview-only path; the real campaign flow (`triggerRealCampaign`) is unaffected and still gated on a real dismissal.
- Redesign the test console: card-style sections, trimmed explanations, bounded/scrollable log output, and a nicer product card (image, price, prominent button) shared by the real campaign and the demo recommendations preview.
- Fix (review): "Сбросить статус отзывов" only cleared `ReviewStatusStore`, leaving the SKU excluded by `ReviewPromptIntegration`'s own in-session `SubmittedReviews` cache until relaunch — added `ReviewPromptIntegration.clearSubmittedReviews()` and route the reset through a single `ReviewPromptCoordinator.resetReviewStatus()` that clears both.
- Fix (review): the test console's scenarios and `loadRecommendations()` shared one mutable `TestConsoleReviewAPI`, so overlapping runs could leak `shouldThrow`/`ineligibleSkus`/`requestedSkuBatches` into each other. `TestConsoleReviewAPI` is now configured once at construction and never mutated; every scenario and `loadRecommendations()` builds its own instance via `makeIntegration`, and both are also guarded against re-entrant calls (`isRunningScenarios`/`isLoadingRecommendations`) with their buttons disabled while in flight.

## 1.0.6

* Add presentation lock to suppress campaign display

## 1.0.5

* Remove force unwrap
* Use child controller for snackbar
* Make snackbar dismiss idempotent
* Add custom font
* Add background image
* Fix bottom sheet layout
* Add GravityWebView
* Add loader to inline view
* Add verticalAlignment to Style for content alignment
* Add element with type ITEMS_CONTAINER and campaign steps logic
* Support layoutWidth in GravityText
* Add GravityInlineListView
* Fallback products container type to row
* Fix products container layout
* Fix image sizing without height
* Fix custom font weight
* Fix image rendering

## 1.0.4

* Marked `GravityLogListener` as `@Sendable`

## 1.0.3

* Added `setLogListener` to forward SDK logs to a custom callback

## 1.0.2

* Improved SDK log visibility

## 1.0.1

* Removed trailing commas

## 1.0.0

* Public methods no longer crash when called before `GravitySDK.initialize()`
* Default `logLevel` is now `.error` instead of `.none`

## 0.1.0

* Replace `import SwiftUICore` with `import SwiftUI`

## 0.0.9

* Initial release
