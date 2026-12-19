import SwiftUI
import WebKit

struct AccessPolicy {
    enum Destination { case resource, callback, issuer, blocked }

    let resource: URL
    private(set) var started = false
    private(set) var issuer: String?

    mutating func destination(_ url: URL?, method: String?) -> Destination {
        guard let url, url.scheme == "https", url.user == nil, url.password == nil,
              url.fragment == nil, url.port == nil || url.port == 443,
              let host = url.host()?.lowercased(), let app = resource.host()?.lowercased()
        else { return .blocked }

        let path = url.path(percentEncoded: true)
        if host == app {
            guard method == "GET" else { return .blocked }
            if issuer != nil, path == "/cdn-cgi/access/authorized" { return .callback }
            guard url.absoluteString == resource.absoluteString,
                  (path == "/" && url.query() == "locale=en") ||
                  (path == "/mobile/v1/snapshot" && url.query() == nil)
            else { return .blocked }
            started = true
            return .resource
        }

        let login = "/cdn-cgi/access/login/\(app)"
        if started, issuer == nil, method == "GET", path == login,
           host.wholeMatch(of: /[a-z0-9-]+\.cloudflareaccess\.com/) != nil {
            issuer = host
        }
        guard host == issuer, method == "GET" || method == "POST",
              path == login || path == "/cdn-cgi/access/verify-code/\(app)" ||
              path == "/cdn-cgi/access/callback"
        else { return .blocked }
        return .issuer
    }

    func session(in cookies: [HTTPCookie]) -> HTTPCookie? {
        guard issuer != nil, let app = resource.host()?.lowercased() else { return nil }
        return cookies.first {
            $0.name == "CF_Authorization" && $0.isSecure && $0.path == "/" &&
            [app, "." + app].contains($0.domain.lowercased()) &&
            ($0.expiresDate ?? .distantFuture) > Date() &&
            $0.value.wholeMatch(of: /[A-Za-z0-9._-]+/) != nil
        }
    }
}

struct AccessSignIn: UIViewRepresentable {
    @Environment(\.scenePhase) private var phase
    let url: URL
    let onSuccess: (HTTPCookie) -> Void
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        view.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        // Hide the email and code when the app switcher captures the sheet.
        view.isHidden = phase != .active
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.active = false
        view.stopLoading()
        view.navigationDelegate = nil
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let signIn: AccessSignIn
        private var policy: AccessPolicy
        var active = true

        init(_ signIn: AccessSignIn) {
            self.signIn = signIn
            policy = AccessPolicy(resource: signIn.url)
        }

        private func finish(_ cookie: HTTPCookie? = nil) {
            guard active else { return }
            active = false
            if let cookie { signIn.onSuccess(cookie) } else { signIn.onFailure() }
        }

        func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard active, action.targetFrame?.isMainFrame == true else { return .cancel }
            switch policy.destination(action.request.url, method: action.request.httpMethod) {
            case .blocked:
                finish()
                return .cancel
            case .resource where policy.issuer != nil:
                let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
                if let session = policy.session(in: cookies) {
                    finish(session)
                    return .cancel
                }
                return active ? .allow : .cancel
            default:
                return .allow
            }
        }

        func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard active, response.isForMainFrame else { return .cancel }
            // A redirect may reach the response delegate without another action. Never commit app content.
            switch policy.destination(response.response.url, method: "GET") {
            case .issuer:
                return .allow
            case .callback, .resource:
                let cookies = await view.configuration.websiteDataStore.httpCookieStore.allCookies()
                finish(policy.session(in: cookies))
            case .blocked:
                finish()
            }
            return .cancel
        }

        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            finish()
        }

        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            finish()
        }

        func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
            finish()
        }
    }
}
