import XCTest
import CoreModel
@testable import Surfaces

// BrowserSurface is @MainActor; its static helpers inherit that isolation.
// Under the Swift 6 compiler these calls must come from a MainActor context,
// so the test case itself is MainActor-isolated. (Pre-existing build blocker
// for the whole SwiftPM test bundle — unrelated to git-tab work.)
@MainActor
final class BrowserSurfaceTests: XCTestCase {
    func test_defaultInitialURL_isRemoteCodeFromApp() {
        XCTAssertEqual(BrowserSurface.defaultInitialURL.absoluteString,
                       "https://www.remotecode.io/from-app")
    }

    func test_normalizedInitialURL_mapsAboutBlankToRemoteCodeFromApp() throws {
        let aboutBlank = try XCTUnwrap(URL(string: "about:blank"))

        XCTAssertEqual(BrowserSurface.normalizedInitialURL(aboutBlank).absoluteString,
                       "https://www.remotecode.io/from-app")
    }

    func test_safariUserAgent_identifiesEmbeddedBrowserAsDesktopSafari() {
        let ua = BrowserSurface.safariLikeUserAgent(
            safariVersion: "26.3.1"
        )

        XCTAssertTrue(ua.contains("Macintosh; Intel Mac OS X 10_15_7"))
        XCTAssertTrue(ua.contains("Version/26.3.1 Safari/605.1.15"))
        XCTAssertFalse(ua.contains("RemoteCode"))
        XCTAssertFalse(ua.contains("WKWebView"))
    }

    func test_googleHostDetection_onlyMatchesGoogleDomains() {
        XCTAssertTrue(BrowserSurface.isGoogleHost("google.com"))
        XCTAssertTrue(BrowserSurface.isGoogleHost("www.google.com"))
        XCTAssertFalse(BrowserSurface.isGoogleHost("evilgoogle.com"))
        XCTAssertFalse(BrowserSurface.isGoogleHost("google.com.example"))
    }

    func test_hostNavigationChangeCallbackCarriesExactURLAndTitle() throws {
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: nil, title: "browser")
        var observed: (SurfaceID, String, String?)?
        surface.onNavigationChange = { id, url, title in
            observed = (id, url, title)
        }

        let url = try XCTUnwrap(URL(string: "file:///Users/dev/project/index.html"))
        surface.publishNavigationChange(url: url, title: "Local file")

        XCTAssertEqual(observed?.0, surface.descriptor.id)
        XCTAssertEqual(observed?.1, "file:///Users/dev/project/index.html",
                       "manual host browser navigation must emit the exact URL so iOS can mirror it")
        XCTAssertEqual(observed?.2, "Local file")
        XCTAssertEqual(surface.descriptor.title, "Local file")
    }

    // WHY: a browser.navigate aimed at a background tab must still reach the
    // layout and iOS mirror as the accepted URL. Otherwise quitting before the
    // tab is shown drops the navigation, and iOS shows a URL the Mac never loads.
    func test_navigateWhileHidden_publishesAcceptedURLBeforeTabIsShown() {
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: nil, title: "browser")
        defer { surface.close() }
        var published: [(url: String, title: String?)] = []
        surface.onNavigationChange = { _, url, title in published.append((url, title)) }
        surface.didBecomeHidden()

        _ = surface.navigate(string: "example.com")

        XCTAssertEqual(published.last?.url, "https://example.com",
                       "a hidden tab must publish the normalized URL it accepted")
        XCTAssertEqual(surface.descriptor.metadata["url"], "https://example.com",
                       "the accepted URL must be the tab's retained URL before it is shown")
        XCTAssertFalse(surface.isVisibleForTesting, "publishing the URL must not show the hidden tab")
    }

    func test_toolbarExposesOpenInDefaultBrowserButton() {        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: nil, title: "browser")

        XCTAssertTrue(Self.containsButtonTooltip("Open in Default Browser", in: surface.view),
                      "browser toolbar needs a direct affordance for opening the current URL in the Mac default browser")
    }

    func test_openInDefaultBrowserUsesCurrentRetainedURL() throws {
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: nil, title: "browser")
        let url = try XCTUnwrap(URL(string: "https://example.com/docs"))
        var opened: URL?
        surface.externalURLOpener = { opened = $0 }

        surface.navigate(to: url)
        surface.openInDefaultBrowserAction()

        XCTAssertEqual(opened, url,
                       "opening externally must send the browser tab's current URL to macOS default URL handling")
    }

    func test_navigationStateObserverScriptHooksSPARouteChanges() {
        let script = BrowserSurface.navigationStateObserverScript

        XCTAssertTrue(script.contains("history.pushState"),
                      "SPA link clicks commonly update the URL with pushState, so the browser toolbar must observe that path")
        XCTAssertTrue(script.contains("history.replaceState"),
                      "replaceState must also notify so redirects inside the same document update the toolbar URL")
        XCTAssertTrue(script.contains("popstate"),
                      "Back/Forward inside an SPA must resync the address bar after the history entry changes")
        XCTAssertTrue(script.contains(BrowserSurface.navigationStateMessageHandlerName),
                      "the injected script must post route changes back to BrowserSurface")
    }

    func test_navigationChromeSyncUsesClickedPageURLAndHistoryState() throws {
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: nil, title: "browser")
        let accountURL = try XCTUnwrap(URL(string: "https://remotecode.io/account"))
        var observed: (String, String?)?
        surface.onNavigationChange = { _, url, title in
            observed = (url, title)
        }

        surface.syncNavigationChromeForTesting(
            url: accountURL,
            title: "My account",
            canGoBack: true,
            canGoForward: false
        )

        XCTAssertEqual(surface.addressBarStringForTesting, "https://remotecode.io/account",
                       "after an in-page link changes WebKit's URL, the toolbar must show the clicked page URL instead of the original page")
        XCTAssertTrue(surface.backButtonIsEnabledForTesting,
                      "after a clicked link creates browser history, Back must become enabled")
        XCTAssertFalse(surface.forwardButtonIsEnabledForTesting,
                       "Forward must stay disabled until the user actually goes back")
        XCTAssertEqual(observed?.0, "https://remotecode.io/account",
                       "the iOS mirror must receive the same URL that the toolbar shows")
        XCTAssertEqual(observed?.1, "My account")
        XCTAssertEqual(surface.descriptor.metadata["url"], "https://remotecode.io/account")
    }

    // SEP-3: url/title KVO, didFinish, and the SPA script payload all fire
    // for one navigation. Repeats with identical url+title must not re-fan-out
    // (snapshot-save schedule + BotBrowserStore write + EventBus publish),
    // while any change must still reach the iOS mirror.
    func test_repeatNavigationPublish_dedupesIdenticalValues() throws {
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: nil, title: "browser")
        var fireCount = 0
        surface.onNavigationChange = { _, _, _ in fireCount += 1 }
        let url = try XCTUnwrap(URL(string: "https://example.com/docs"))

        surface.publishNavigationChange(url: url, title: "Docs")
        surface.publishNavigationChange(url: url, title: "Docs")
        surface.publishNavigationChange(url: url, title: "Docs")
        XCTAssertEqual(fireCount, 1,
            "identical repeats must fan out once so snapshot saves and mirror publishes stay latest-wins")

        surface.publishNavigationChange(url: url, title: "Docs v2")
        XCTAssertEqual(fireCount, 2,
            "a changed title must still emit host state for the iOS mirror")

        let other = try XCTUnwrap(URL(string: "https://example.com/other"))
        surface.publishNavigationChange(url: other, title: "Docs v2")
        XCTAssertEqual(fireCount, 3,
            "a changed URL must still emit host state for the iOS mirror")
    }

    func testSameFileReloadAdvancesDocumentRevisionButTitleUpdateDoesNot() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).html")
        try Data("<title>Fixture</title><p>local</p>".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: url)
        defer { surface.close() }
        var announced: [Int] = []
        surface.onNavigationChange = { [weak surface] _, address, _ in
            if address == url.absoluteString, let revision = surface?.documentRevision { announced.append(revision) }
        }
        let firstLoad = expectation(description: "First local document finished")
        surface.onBusyStateChanged = { if !$0 { firstLoad.fulfill() } }
        await fulfillment(of: [firstLoad], timeout: 10)
        let first = try XCTUnwrap(surface.snapshot()["browser_document_revision"].flatMap(Int.init))
        XCTAssertGreaterThan(first, 0)
        XCTAssertTrue(announced.contains(first))
        surface.publishNavigationChange(url: url, title: "New title")
        XCTAssertEqual(surface.snapshot()["browser_document_revision"], String(first))
        try Data("<title>Fixture</title><p>changed at same address</p>".utf8).write(to: url)
        let reload = expectation(description: "Same local document reloaded")
        surface.onBusyStateChanged = { if !$0 { reload.fulfill() } }
        surface.reloadAction()
        await fulfillment(of: [reload], timeout: 10)
        XCTAssertEqual(surface.currentURL(), url.absoluteString)
        XCTAssertEqual(surface.snapshot()["browser_document_revision"], String(first + 1))
        XCTAssertEqual(announced.last, first + 1)
        let text: String? = await withCheckedContinuation { continuation in
            surface.evaluate("document.body.innerText") { value, _ in continuation.resume(returning: value as? String) }
        }
        XCTAssertEqual(text?.trimmingCharacters(in: .whitespacesAndNewlines), "changed at same address")
    }

    // A navigation sent to a background tab from iOS, the CLI or a Bot must not be
    // dropped when the resident page changes its own URL before the tab is shown:
    // the RPC already reported success, so the user would keep seeing the old page.
    func test_navigateWhileHidden_loadsTargetWhenResidentPageChangesURLBeforeShow() async throws {
        let a = try writeFixture("a")
        let b = try writeFixture("b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        surface.didBecomeHidden()
        surface.navigate(to: b)
        var published: [String] = []
        surface.onNavigationChange = { _, url, _ in published.append(url) }
        surface.evaluate("location.hash = 'x'") { _, _ in }
        var href: String?
        for _ in 0..<200 {
            href = await withCheckedContinuation { continuation in
                surface.evaluate("location.href") { value, _ in continuation.resume(returning: value as? String) }
            }
            if href?.hasSuffix("#x") == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(href?.hasSuffix("#x") == true, "resident page must reach #x while hidden")
        XCTAssertEqual(surface.descriptor.metadata["url"], b.absoluteString,
                       "a resident page URL change must not overwrite a pending hidden target")
        XCTAssertEqual(surface.currentURL(), b.absoluteString)
        XCTAssertFalse(published.contains { $0.hasSuffix("#x") },
                       "the resident page's #x change must not publish while the target is pending")

        let landed = expectation(description: "Deferred target loaded on show")
        landed.assertForOverFulfill = false
        let settled = expectation(description: "Deferred load finished")
        settled.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url == b.absoluteString { landed.fulfill() } }
        surface.onBusyStateChanged = { if !$0 { settled.fulfill() } }
        surface.didBecomeVisible()
        await fulfillment(of: [landed, settled], timeout: 10)
        XCTAssertEqual(surface.currentURL(), b.absoluteString,
                       "the tab shown after a hidden navigate must display the navigate target, not the resident page's own URL")
        XCTAssertEqual(surface.addressBarStringForTesting, b.absoluteString)
        XCTAssertEqual(surface.descriptor.metadata["url"], b.absoluteString,
                       "the iOS mirror must receive the deferred target after show")
    }

    func test_navigateWhileHidden_loadsTargetOnShowWithoutLoadingWhileHidden() async throws {
        let a = try writeFixture("a")
        let b = try writeFixture("b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        var loadStartsWhileHidden = 0
        surface.onBusyStateChanged = { if $0 { loadStartsWhileHidden += 1 } }
        surface.didBecomeHidden()
        surface.navigate(to: b)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(loadStartsWhileHidden, 0,
                       "a hidden tab must not start a load for navigate; the resident page stays until shown (QA-MAC_BROWSER-004)")
        XCTAssertEqual(surface.currentURL(), b.absoluteString,
                       "a pending hidden navigate is the tab's URL until it loads")

        let landed = expectation(description: "Deferred target loaded on show")
        landed.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url == b.absoluteString { landed.fulfill() } }
        surface.didBecomeVisible()
        await fulfillment(of: [landed], timeout: 10)
        XCTAssertEqual(surface.currentURL(), b.absoluteString)
    }

    // WHY: every reader (browser.url.get, mirror_url.get, reconnect snapshot) must
    // report the same target as the surface.browser push for a hidden tab, or the
    // iOS readback flips the mirror back to the resident page.
    func test_currentURL_reportsHiddenTargetUntilShown() async throws {
        let a = try writeFixture("a")
        let b = try writeFixture("b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        surface.didBecomeHidden()
        surface.navigate(to: b)
        XCTAssertEqual(surface.currentURL(), b.absoluteString,
                       "a hidden navigate must be the tab's URL for every reader before the tab is shown")

        let landed = expectation(description: "Deferred target loaded on show")
        landed.assertForOverFulfill = false
        let settled = expectation(description: "Deferred load finished")
        settled.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url == b.absoluteString { landed.fulfill() } }
        surface.onBusyStateChanged = { if !$0 { settled.fulfill() } }
        surface.didBecomeVisible()
        XCTAssertEqual(surface.currentURL(), b.absoluteString,
                       "right after show, the tab reports the target it is loading")
        await fulfillment(of: [landed, settled], timeout: 10)
        XCTAssertEqual(surface.currentURL(), b.absoluteString)
    }

    // Back with no history is a WebKit no-op. It must not discard a navigate() the
    // user made earlier, or showing the tab would leave it on the old page.
    func test_backWithNoHistoryWhileHidden_keepsDeferredNavigation() async throws {
        let a = try writeFixture("a")
        let b = try writeFixture("b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        surface.didBecomeHidden()
        surface.navigate(to: b)
        surface.goBackAction()

        let landed = expectation(description: "Deferred target loaded on show")
        landed.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url == b.absoluteString { landed.fulfill() } }
        surface.didBecomeVisible()
        await fulfillment(of: [landed], timeout: 10)
        XCTAssertEqual(surface.currentURL(), b.absoluteString)
    }

    // A user back/forward/reload sent to a hidden tab is newer than the navigate()
    // it follows: showing the tab must not replay the older navigate over it.
    func test_userReloadWhileHidden_discardsOlderDeferredNavigation() async throws {
        let a = try writeFixture("a")
        let b = try writeFixture("b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        surface.didBecomeHidden()
        surface.navigate(to: b)
        let reloaded = expectation(description: "Hidden reload committed the resident page")
        reloaded.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url == a.absoluteString { reloaded.fulfill() } }
        surface.reloadAction()
        await fulfillment(of: [reloaded], timeout: 10)

        var published: [String] = []
        surface.onNavigationChange = { _, url, _ in published.append(url) }
        surface.didBecomeVisible()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertFalse(published.contains(b.absoluteString),
                       "the reload was sent after navigate(b); showing the tab must not load b over it")
        XCTAssertEqual(surface.currentURL(), a.absoluteString)
    }

    func test_showingHiddenTabWithoutPendingNavigation_doesNotReloadResidentPage() async throws {
        let a = try writeFixture("a")
        defer { try? FileManager.default.removeItem(at: a) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        var loadStarts = 0
        surface.onBusyStateChanged = { if $0 { loadStarts += 1 } }
        surface.didBecomeHidden()
        surface.didBecomeVisible()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(loadStarts, 0,
                       "switching tabs with nothing pending must keep the resident document (scroll, form input, history)")
        XCTAssertEqual(surface.currentURL(), a.absoluteString)
    }

    // Text the user is typing in the address bar must survive page events that
    // report a URL in the background (load finish, SPA route change): replacing
    // the field discards the half-typed input. Esc must still revert to the
    // current page URL, so the snapshot keeps tracking those events.
    func test_pageUrlChangeDoesNotReplaceAddressBarTextBeingTyped() async throws {
        let a = try writeFixture("a")
        defer { try? FileManager.default.removeItem(at: a) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        surface.view.frame = window.contentView!.bounds
        surface.view.autoresizingMask = [.width, .height] as NSView.AutoresizingMask
        window.contentView?.addSubview(surface.view)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        surface.focusAddressBar()
        let field = try XCTUnwrap(Self.addressField(in: surface.view))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView,
                                   "the address bar must have a field editor while focused")
        editor.string = "half typed"
        XCTAssertEqual(field.stringValue, "half typed",
                       "precondition: the field must hold the typed text, the guard reads it")

        let reloaded = expectation(description: "Reload finished")
        surface.onBusyStateChanged = { if !$0 { reloaded.fulfill() } }
        surface.reloadAction()
        await fulfillment(of: [reloaded], timeout: 10)
        XCTAssertEqual(editor.string, "half typed",
                       "a finished page load must not replace the address text the user is typing")

        let hashed = expectation(description: "Page changed its own URL")
        hashed.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url.hasSuffix("#x") { hashed.fulfill() } }
        surface.evaluate("location.hash = 'x'") { _, _ in }
        await fulfillment(of: [hashed], timeout: 10)
        XCTAssertEqual(editor.string, "half typed",
                       "an SPA URL change must not replace the address text the user is typing")

        let escaped = surface.control(field, textView: editor,
                                      doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(escaped)
        XCTAssertTrue(surface.currentURL().hasSuffix("#x"))
        XCTAssertEqual(field.stringValue, surface.currentURL(),
                       "Esc must revert to the current page URL, not the URL from before the page event")
    }

    // Without focus the address bar is the page's URL mirror: a navigation that
    // completes while the user is not typing must still update it.
    func test_navigationWithoutEditingUpdatesAddressBar() async throws {
        let a = try writeFixture("a")
        let b = try writeFixture("b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        let landed = expectation(description: "Target loaded")
        landed.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url == b.absoluteString { landed.fulfill() } }
        surface.navigate(to: b)
        await fulfillment(of: [landed], timeout: 10)
        XCTAssertEqual(surface.addressBarStringForTesting, b.absoluteString)
    }

    // Submitting the address bar keeps the field editor active. Page URL changes that
    // follow must still reach the field, or it shows a stale URL until the user clicks away.
    func test_pageUrlChangeAfterSubmitUpdatesFocusedAddressBar() async throws {
        let a = try writeFixture("a")
        let b = try writeFixture("b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        surface.view.frame = window.contentView!.bounds
        surface.view.autoresizingMask = [.width, .height] as NSView.AutoresizingMask
        window.contentView?.addSubview(surface.view)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        surface.focusAddressBar()
        let field = try XCTUnwrap(Self.addressField(in: surface.view))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText(b.absoluteString, replacementRange: editor.selectedRange())
        XCTAssertEqual(field.stringValue, b.absoluteString,
                       "precondition: typed text must reach the field, the guard reads it")

        let submitted = expectation(description: "Submitted URL loaded")
        submitted.assertForOverFulfill = false
        surface.onBusyStateChanged = { if !$0 { submitted.fulfill() } }
        _ = field.sendAction(field.action, to: field.target)
        await fulfillment(of: [submitted], timeout: 10)
        XCTAssertEqual(surface.currentURL(), b.absoluteString)
        XCTAssertNotNil(field.currentEditor(), "precondition: focus must stay in the field after submit")

        let hashed = expectation(description: "Page changed its own URL after submit")
        hashed.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url.hasSuffix("#x") { hashed.fulfill() } }
        surface.evaluate("location.hash = 'x'") { _, _ in }
        await fulfillment(of: [hashed], timeout: 10)
        XCTAssertEqual(field.stringValue, surface.currentURL(),
                       "a page URL change after submit must update the focused address bar")
    }

    // Submitted text is often not the URL that loads: padding, a search query, about:blank.
    // navigate(to:) writes the normalized URL into the focused field; later page URL
    // changes must still reach it, or the guard blocks them until the field loses focus.
    func test_pageUrlChangeAfterSubmittingUnnormalizedTextUpdatesFocusedAddressBar() async throws {
        let a = try writeFixture("a")
        let b = try writeFixture("b")
        defer { try? FileManager.default.removeItem(at: a); try? FileManager.default.removeItem(at: b) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: a)
        defer { surface.close() }
        await waitForIdle(surface)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        surface.view.frame = window.contentView!.bounds
        surface.view.autoresizingMask = [.width, .height] as NSView.AutoresizingMask
        window.contentView?.addSubview(surface.view)
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        surface.focusAddressBar()
        let field = try XCTUnwrap(Self.addressField(in: surface.view))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let padded = "  \(b.absoluteString)  "
        editor.insertText(padded, replacementRange: editor.selectedRange())
        XCTAssertEqual(field.stringValue, padded, "precondition: typed text must reach the field, the guard reads it")

        let submitted = expectation(description: "Submitted URL loaded")
        submitted.assertForOverFulfill = false
        surface.onBusyStateChanged = { if !$0 { submitted.fulfill() } }
        _ = field.sendAction(field.action, to: field.target)
        await fulfillment(of: [submitted], timeout: 10)
        XCTAssertEqual(surface.currentURL(), b.absoluteString)
        XCTAssertNotNil(field.currentEditor(), "precondition: focus must stay in the field after submit")
        XCTAssertEqual(field.stringValue, b.absoluteString,
                       "the focused field must show the normalized URL, not the padded input")

        let hashed = expectation(description: "Page changed its own URL after submit")
        hashed.assertForOverFulfill = false
        surface.onNavigationChange = { _, url, _ in if url.hasSuffix("#x") { hashed.fulfill() } }
        surface.evaluate("location.hash = 'x'") { _, _ in }
        await fulfillment(of: [hashed], timeout: 10)
        XCTAssertEqual(field.stringValue, b.absoluteString + "#x",
                       "a page URL change after submitting padded text must still update the focused address bar")
    }

    private static func addressField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.accessibilityIdentifier() == "browser.url-field" {
            return field
        }
        for subview in view.subviews {
            if let field = addressField(in: subview) { return field }
        }
        return nil
    }

    // Agents and paired devices fill forms with paths and code; the page must receive
    // the exact text, never run it, and report a bad ref instead of a broken script.
    func test_automationStrings_reachThePageAsText() async throws {
        let page = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).html")
        try Data(#"<textarea></textarea><p data-x="${a}">x</p>"#.utf8).write(to: page)
        defer { try? FileManager.default.removeItem(at: page) }
        let surface = BrowserSurface(workspaceID: WorkspaceID(), initialURL: page)
        defer { surface.close() }
        await waitForIdle(surface)
        _ = await withCheckedContinuation { c in surface.snapshot { c.resume(returning: $0) } }

        let text = "C:\\new ${1+1} ` \" '\r\n\u{2028}"
        for kind in ["fill", "type"] {
            _ = await withCheckedContinuation { c in surface.performAction("fill", ref: "rc2-1", value: "") { c.resume(returning: $0) } }
            let result = await withCheckedContinuation { c in surface.performAction(kind, ref: "rc2-1", value: text) { c.resume(returning: $0) } }
            XCTAssertEqual(result, #"{"ok":true}"#, kind)
            let typed: String? = await withCheckedContinuation { c in
                surface.evaluate("document.querySelector('textarea').value") { value, _ in c.resume(returning: value as? String) }
            }
            // CRLF must arrive as one line break.
            XCTAssertEqual(typed.map { Array($0.utf8) }, Array(text.replacingOccurrences(of: "\r\n", with: "\n").utf8), kind)
        }

        let badRef = await withCheckedContinuation { c in surface.performAction("click", ref: #"a"b"#, value: nil) { c.resume(returning: $0) } }
        XCTAssertTrue(badRef.contains("ref not found"), badRef)
        let badKind = await withCheckedContinuation { c in surface.performAction(#"a"b"#, ref: "rc2-1", value: nil) { c.resume(returning: $0) } }
        XCTAssertEqual(badKind, #"{"ok":true}"#)
        let found = await withCheckedContinuation { c in surface.waitFor(#"[data-x="${a}"]"#, timeoutMs: 2000) { c.resume(returning: $0) } }
        XCTAssertEqual(found, #"{"ok":true}"#)
    }

    private func writeFixture(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-\(name).html")
        try Data("<title>\(name)</title><p>\(name)</p>".utf8).write(to: url)
        return url
    }

    private func waitForIdle(_ surface: BrowserSurface) async {
        let idle = expectation(description: "Browser load finished")
        idle.assertForOverFulfill = false
        surface.onBusyStateChanged = { if !$0 { idle.fulfill() } }
        await fulfillment(of: [idle], timeout: 10)
    }

    private static func containsButtonTooltip(_ tooltip: String, in view: NSView) -> Bool {
        if let button = view as? NSButton, button.toolTip == tooltip {
            return true
        }
        return view.subviews.contains { containsButtonTooltip(tooltip, in: $0) }
    }
}
