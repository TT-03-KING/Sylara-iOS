import SwiftUI
import WebKit

/// Signs in by letting the user log in on the provider's own web page.
///
/// This is the only route that does not require reimplementing the platform's
/// request signing: the page does its own authentication, and the session cookie
/// is what every later API call needs. It is also the route the desktop build
/// takes ("网页登录窗口"), for the same reason.
///
/// It adds **one** account per presentation, into the role it was opened for.
/// The sheet deliberately logs the site out first: the shared web data store
/// keeps the previous account signed in, so opening the sheet again used to
/// return the same cookie immediately and made "add the member account" look
/// broken — it silently re-added the account that was already there.
struct OnlineLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(OnlineMusicService.self) private var online

    /// Which role the account being added should take.
    ///
    /// The login itself is identical for both; the role only decides where the
    /// resulting record is pointed. Defaulting to `.content` keeps every
    /// existing call site ("sign in") meaning what it did before.
    var role: OnlineAccountRole = .content

    /// Guards against the poll firing twice while the sheet animates away.
    @State private var captured = false
    @State private var isFinishing = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            LoginWebView { cookie in
                guard !captured else { return }
                captured = true
                adopt(cookie)
            }
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(role == .content ? "登录内容账号" : "登录会员账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
            .overlay(alignment: .top) {
                VStack(spacing: Sp.xs) {
                    Text(
                        role == .content
                            ? "登录后，歌单、推荐和收藏都来自这个账号。"
                            : "登录后，播放时借用这个账号的会员权限，不读取它的推荐。"
                    )
                    Text("账号只保存在本机钥匙串。")
                        .foregroundStyle(.secondary)
                }
                .font(Ty.caption2)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Sp.l)
                .padding(.vertical, Sp.s)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial)
                // A hint, not a control: it must not swallow a tap meant for
                // the page underneath.
                .allowsHitTesting(false)
            }
            .overlay {
                if isFinishing {
                    ZStack {
                        Color.black.opacity(0.12).ignoresSafeArea()
                        ProgressView("正在读取账号…")
                            .padding(Sp.l)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Rd.panel))
                    }
                }
            }
            .alert(
                "登录没有完成",
                isPresented: Binding(
                    get: { errorText != nil },
                    set: { if !$0 { errorText = nil } }
                )
            ) {
                Button("知道了", role: .cancel) {
                    // Let the user try again in the same sheet instead of having
                    // to reopen it and type the password a second time.
                    captured = false
                }
            } message: {
                Text(errorText ?? "")
            }
        }
    }

    /// Resolves the profile before storing anything, so a cookie the site issued
    /// but the API rejects never becomes a nameless entry in the account list.
    private func adopt(_ cookie: String) {
        isFinishing = true
        Task { @MainActor in
            do {
                _ = try await online.addAccount(cookie: cookie, role: role)
                isFinishing = false
                dismiss()
            } catch {
                isFinishing = false
                errorText = error.localizedDescription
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
        context.coordinator.startWatching(webView)
        // Start from a clean site state, then load. Without the wipe, a previous
        // account's cookie is still in the shared store and the page logs itself
        // back in — which made adding a *second* account impossible.
        Self.clearSiteData(in: configuration.websiteDataStore) {
            webView.load(URLRequest(url: URL(string: "https://music.163.com/#/login")!))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stopWatching()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onCookie: onCookie)
    }

    /// Wipes cookies and site storage for the provider.
    ///
    /// The whole store is cleared rather than just the 163 cookies: this store
    /// exists for the login page alone, and leaving `localStorage` behind kept
    /// a stale session visible to the page even after the cookies were gone.
    private static func clearSiteData(in store: WKWebsiteDataStore, completion: @escaping () -> Void) {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        store.removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async(execute: completion)
        }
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
