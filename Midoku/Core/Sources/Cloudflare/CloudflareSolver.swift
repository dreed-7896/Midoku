import UIKit
import WebKit

/// One Cloudflare check: a web view behind the app gets a while to pass by itself, then the page is
/// shown for the user to complete.
@MainActor
final class CloudflareSolver: NSObject, PopupWebViewHandler {
    private let request: URLRequest
    private let host: String
    private var webView: WKWebView?
    private var popup: WebViewViewController?
    private var showNow = false
    private var canceled = false

    /// How long the check may take before the user is asked.
    private static let automaticLimit: TimeInterval = 20
    /// A shown page that nobody completes is given up on eventually, so its requests don't wait forever.
    private static let manualLimit: TimeInterval = 180

    nonisolated init(request: URLRequest, host: String) {
        self.request = request
        self.host = host
        super.init()
    }

    func solve() async throws {
        // Background refreshes can't show or run a web page.
        guard UIApplication.shared.applicationState != .background, let window = await Self.waitForWindow() else {
            throw CloudflareHandler.HandleError.missingParentView
        }
        let webView = makeWebView(in: window)
        self.webView = webView
        defer { cleanUp() }

        let oldClearance = Set((HTTPCookieStorage.shared.cookies ?? [])
            .filter { $0.name == "cf_clearance" && $0.applies(to: host) }.map(\.value))
        await Self.removeClearance(for: host, matching: oldClearance)
        webView.load(request)

        let banner = CloudflareBanner.shared
        banner.show(.checking(host: host), in: window, onShow: { [weak self] in self?.showNow = true },
                    onCancel: { [weak self] in self?.canceled = true })

        if try await waitUntilPassed(oldClearance, limit: Self.automaticLimit, stopsForUser: true) {
            banner.show(.passed(host: host), in: window)
            return
        }

        // Didn't pass by itself, or the user asked to see it.
        banner.hide()
        guard present(webView) else { throw CloudflareHandler.HandleError.missingParentView }
        do {
            guard try await waitUntilPassed(oldClearance, limit: Self.manualLimit, stopsForUser: false) else {
                throw CloudflareHandler.HandleError.timedOut
            }
            await dismissPopup()
            banner.show(.passed(host: host), in: window)
        } catch {
            await dismissPopup()
            banner.show(.failed(host: host), in: window)
            throw error
        }
    }

    /// Checks twice a second for the clearance cookie. Returns false when time is up or the user wants the page.
    private func waitUntilPassed(_ oldClearance: Set<String>, limit: TimeInterval, stopsForUser: Bool) async throws -> Bool {
        let deadline = Date.now.addingTimeInterval(limit)
        while Date.now < deadline {
            if canceled { throw CloudflareHandler.HandleError.canceled }
            if stopsForUser, showNow { return false }
            if await passed(oldClearance) { return true }
            try await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    private func passed(_ oldClearance: Set<String>) async -> Bool {
        guard let webView else { return false }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies().filter { $0.applies(to: host) }
        let cleared = cookies.contains { $0.name == "cf_clearance" && !oldClearance.contains($0.value) }
        guard cleared else { return false }
        // The cookie can arrive while the challenge page is still up; wait for the real one.
        guard await !isChallengePage(webView) else { return false }
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == "cf_clearance" && cookie.applies(to: host) {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        cookies.forEach(HTTPCookieStorage.shared.setCookie)
        return true
    }

    private func isChallengePage(_ webView: WKWebView) async -> Bool {
        let script = """
        (typeof window._cf_chl_opt !== 'undefined'
            || document.getElementById('challenge-error-title') !== null
            || document.getElementById('challenge-error-text') !== null
            || document.title === 'Just a moment...') ? 1 : 0
        """
        return (try? await webView.evaluateJavaScript(script)) as? Int == 1
    }

    // MARK: Web view

    /// Full size and behind the app's own views: the check doesn't run properly in a page without a size.
    private func makeWebView(in window: UIWindow) -> WKWebView {
        let userAgent = request.value(forHTTPHeaderField: "User-Agent")
        let config = WKWebViewConfiguration()
        // match web view rendering mode with user agent
        if let userAgent, userAgent.contains("iPhone") || userAgent.contains("iPad") {
            config.defaultWebpagePreferences.preferredContentMode = .mobile
        }
        let webView = WKWebView(frame: window.bounds, configuration: config)
        webView.customUserAgent = userAgent
        webView.isUserInteractionEnabled = false
        webView.accessibilityElementsHidden = true
        window.insertSubview(webView, at: 0)
        return webView
    }

    /// The clearance that just got refused is dropped, so the page has to be checked again.
    private static func removeClearance(for host: String, matching values: Set<String>) async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await store.allCookies() where cookie.name == "cf_clearance" && cookie.applies(to: host) && values.contains(cookie.value) {
            await store.deleteCookie(cookie)
        }
    }

    private func present(_ webView: WKWebView) -> Bool {
        guard let parent = Self.topViewController() else { return false }
        let popup = WebViewViewController(request: request, handler: self)
        self.popup = popup
        webView.removeFromSuperview()
        webView.isUserInteractionEnabled = true
        webView.accessibilityElementsHidden = false
        webView.frame = popup.view.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        popup.view.addSubview(webView)
        parent.present(popup, animated: true)
        return true
    }

    private func dismissPopup() async {
        guard let popup else { return }
        self.popup = nil
        popup.handler = nil
        guard popup.presentingViewController != nil else { return }
        await withCheckedContinuation { continuation in
            popup.dismiss(animated: true) { continuation.resume() }
        }
    }

    private func cleanUp() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView = nil
    }

    // The solver watches the cookies itself; only the user closing the page matters here.
    func navigated(webView: WKWebView, for request: URLRequest) {}
    func canceled(request: URLRequest) { canceled = true }

    // MARK: Window

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
            ?? UIApplication.shared.firstKeyWindow
    }

    /// The window can be missing for a moment at launch.
    private static func waitForWindow() async -> UIWindow? {
        for _ in 0..<20 {
            if let window, window.rootViewController != nil { return window }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private static func topViewController() -> UIViewController? {
        var top = window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}
