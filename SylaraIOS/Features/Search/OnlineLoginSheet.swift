import SwiftUI
import WebKit

/// Signs in by letting the user log in on the provider's own web page.
///
/// This is the only route that does not require reimplementing the platform's
/// request signing: the page does its own authentication, and the session cookie
/// is what every later API call needs. It is also the route the desktop build
/// takes ("网页登录窗口"), for the same reason.
struct OnlineLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(OnlineMusicService.self) private var online

    /// Guards against the poll firing twice while the sheet animates away.
    @State private var captured = false

    var body: some View {
        NavigationStack {
            LoginWebView { cookie in
                guard !captured else { return }
                captured = true
                online.session.adopt(cookie: cookie)
                // The next search has to see the cookie, so the cached results
                // of the anonymous session are dropped — and the home sections
                // are reloaded, because the sheet is about to close and the
                // screen underneath will not reappear.
                online.clear()
                Task { @MainActor in
                    // The previous account's shelves must not be on screen for
                    // the moment the new session takes to load.
                    online.clearHome()
                    await online.loadHome(force: true)
                }
                dismiss()
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle("登录网易云音乐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .overlay(alignment: .top) {
                Text("登录成功后会回到设置页，账号只保存在本机钥匙串。")
                    .font(Ty.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, Sp.l)
                    .padding(.vertical, Sp.s)
                    .frame(maxWidth: .infinity)
                    .background(.ultraThinMaterial)
                    // A hint, not a control: it must not swallow a tap meant for
                    // the page underneath.
                    .allowsHitTesting(false)
            }
        }
    }
}

/// The web view itself, plus the cookie watch that makes the sheet close on its
/// own once the user is signed in.
private struct LoginWebView: UIViewRepresentable {
    let onCookie: (String) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // The persistent store, not `.nonPersistent()`: the site's own login
        // flow sets cookies in stages, and a store that is thrown away when the
        // sheet closes would leave the second stage unauthenticated.
        configuration.websiteDataStore = .default()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = Self.userAgent
        webView.load(URLRequest(url: URL(string: "https://music.163.com/#/login")!))
        context.coordinator.startWatching(webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stopWatching()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onCookie: onCookie)
    }

    /// The site serves a different, less capable page to an obviously embedded
    /// web view; a mobile Safari string gets the normal one.
    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onCookie: (String) -> Void
        private var timer: Timer?
        private weak var webView: WKWebView?
        private var hasFinished = false

        init(onCookie: @escaping (String) -> Void) {
            self.onCookie = onCookie
        }

        func startWatching(_ webView: WKWebView) {
            self.webView = webView
            // A poll rather than a single check on `didFinish`: the page sets
            // `MUSIC_U` from an XHR after the document has loaded, so a check
            // tied to navigation would always run one step too early.
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.checkCookies()
            }
            timer.tolerance = 0.3
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
            checkCookies()
        }

        func stopWatching() {
            timer?.invalidate()
            timer = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            hasFinished = true
            checkCookies()
        }

        private func checkCookies() {
            guard let store = webView?.configuration.websiteDataStore.httpCookieStore else {
                return
            }
            store.getAllCookies { [weak self] cookies in
                // `getAllCookies` calls back on the main queue, but the work is
                // dispatched explicitly so the UI hop is not left implicit.
                DispatchQueue.main.async {
                    self?.handle(cookies)
                }
            }
        }

        private func handle(_ cookies: [HTTPCookie]) {
            let providerCookies = cookies.filter { cookie in
                cookie.domain.contains("music.163.com") || cookie.domain.contains("163.com")
            }
            guard providerCookies.contains(where: { $0.name == "MUSIC_U" && !$0.value.isEmpty })
            else {
                return
            }
            // `__csrf` is derived from `MUSIC_U` and the site also expects it for
            // anything that writes, so the whole jar is forwarded rather than the
            // one cookie that proves the login.
            let header = providerCookies
                .map { "\($0.name)=\($0.value)" }
                .joined(separator: "; ")
            stopWatching()
            onCookie(header)
        }
    }
}
