import Foundation

/// What the app needs from an online music source.
///
/// Deliberately three methods. Everything the player and the UI care about —
/// searching, resolving something playable, and getting lyrics — is expressed
/// here, so swapping the backend means writing one new conformance instead of
/// touching the player or the search screen.
protocol OnlineMusicProvider: Sendable {
    var id: String { get }
    var displayName: String { get }
    func search(query: String, limit: Int, offset: Int) async throws -> OnlineSearchPage
    /// A URL `AVPlayer` can stream. Providers whose links expire are expected to
    /// mint a fresh one on every call: nothing here is persisted.
    func streamURL(for track: OnlineTrack) async throws -> URL
    func lyrics(for track: OnlineTrack) async throws -> OnlineLyricsPayload?
}

/// Shared HTTP plumbing for the providers.
///
/// `@unchecked Sendable` because `URLSession` is documented as thread-safe and
/// the only stored property is the session itself.
final class OnlineHTTPClient: @unchecked Sendable {
    private let session: URLSession

    init(timeout: TimeInterval = 15) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        configuration.httpAdditionalHeaders = [
            "Accept": "application/json, text/plain, */*",
            "Accept-Language": "zh-CN,zh;q=0.9"
        ]
        // No cookie storage: an ephemeral configuration keeps one search from
        // leaving state behind for the next launch.
        configuration.httpCookieStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: configuration)
    }

    /// GET plus status validation. Non-2xx becomes an `OnlineMusicError` so the
    /// callers never have to inspect a status code themselves.
    func data(for url: URL, headers: [String: String] = [:]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return try await send(request)
    }

    /// Form-encoded POST, the shape every `weapi` route expects.
    func post(
        form: [String: String],
        to url: URL,
        headers: [String: String] = [:]
    ) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.setValue(
            "application/x-www-form-urlencoded",
            forHTTPHeaderField: "Content-Type"
        )
        // Both fields are base64 and hex in practice, so a strict escape set is
        // safe and avoids hand-writing percent encoding for `+` and `=`.
        request.httpBody = form
            .map { key, value in
                let escapedKey = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
                    ?? key
                let escapedValue = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
                    ?? value
                return "\(escapedKey)=\(escapedValue)"
            }
            .joined(separator: "&")
            .data(using: .utf8)
        return try await send(request)
    }

    /// Same as `post`, but also returns the HTTP response for cookie headers.
    ///
    /// The anonymous NetEase account minted for read-only eapi calls needs the
    /// `MUSIC_A` cookie the server sets; the plain `post` only returns a body.
    func postWithResponse(
        form: [String: String],
        to url: URL,
        headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse?) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        request.setValue(
            "application/x-www-form-urlencoded",
            forHTTPHeaderField: "Content-Type"
        )
        request.httpBody = form
            .map { key, value in
                let escapedKey = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
                    ?? key
                let escapedValue = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
                    ?? value
                return "\(escapedKey)=\(escapedValue)"
            }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw OnlineMusicError.malformedResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw OnlineMusicError.badResponse(http.statusCode)
        }
        return (data, http)
    }

    private func send(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OnlineMusicError.malformedResponse
            }
            guard (200..<300).contains(http.statusCode) else {
                throw OnlineMusicError.badResponse(http.statusCode)
            }
            return data
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as OnlineMusicError {
            // A status code is a real answer, not a transport failure: it must
            // reach the caller as itself.
            throw error
        } catch {
            throw OnlineMusicError.serviceUnavailable
        }
    }

    func decode<T: Decodable>(
        _ type: T.Type,
        from url: URL,
        headers: [String: String] = [:]
    ) async throws -> T {
        let data = try await data(for: url, headers: headers)
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw OnlineMusicError.malformedResponse
        }
    }

    /// Follows one redirect and returns where it points, without downloading
    /// the body.
    ///
    /// Needed for stream URLs specifically. The provider answers with a 302 to
    /// a CDN link, and leaving `AVPlayer` to follow it fails in two silent ways:
    /// the target is sometimes a plain `http://` host, which App Transport
    /// Security blocks (the song simply never starts, with no error the user can
    /// act on), and an unavailable track redirects to a small error page that
    /// `AVPlayer` reports as an unreadable asset.
    ///
    /// Resolving here lets the scheme be upgraded to https and turns "not
    /// available" into a message in Chinese. The request carries
    /// `Range: bytes=0-0` so a response that does *not* redirect cannot pull an
    /// entire audio file into memory.
    func resolveRedirect(from url: URL, headers: [String: String] = [:]) async throws -> URL {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }

        let recorder = RedirectRecorder()
        var response: URLResponse?
        do {
            // Destructured into a temporary, not into the `var` above: a tuple
            // pattern cannot carry `let` on the left of an assignment.
            let outcome = try await session.data(for: request, delegate: recorder)
            response = outcome.1
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            // Cancelling a redirect surfaces as a "cancelled" error on some
            // system versions rather than as a 3xx response. The captured
            // location is still the answer we came for, so only treat this as a
            // failure when nothing was captured.
            if recorder.location == nil {
                throw OnlineMusicError.serviceUnavailable
            }
        }

        if let location = recorder.location {
            // The CDN serves the same object over both schemes; the http form is
            // the one the platform links to, and the one iOS refuses.
            guard let upgraded = location.upgradedToHTTPS else {
                throw OnlineMusicError.noStream
            }
            return upgraded
        }

        // No redirect at all. A 2xx means the URL is itself the audio, which is
        // what the caller asked for; anything else means the track is gone.
        guard let http = response as? HTTPURLResponse else {
            throw OnlineMusicError.malformedResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw OnlineMusicError.noStream
        }
        return url
    }
}

/// Captures the target of a redirect and stops the request there.
///
/// `completionHandler(nil)` is what makes the task finish with the 3xx itself
/// instead of following it — the body of a redirect is empty, so nothing is
/// transferred.
private final class RedirectRecorder: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var captured: URL?

    var location: URL? {
        lock.lock()
        defer { lock.unlock() }
        return captured
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        captured = request.url
        lock.unlock()
        completionHandler(nil)
    }
}

extension URL {
    /// Appends a query dictionary to an existing URL, keeping any query already
    /// present. `URLComponents` is used rather than string concatenation so a
    /// keyword containing `&`, `+` or a space is escaped correctly.
    func appendingQuery(_ items: [String: String]) -> URL? {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var queryItems = components.queryItems ?? []
        for (name, value) in items.sorted(by: { $0.key < $1.key }) {
            queryItems.append(URLQueryItem(name: name, value: value))
        }
        components.queryItems = queryItems
        return components.url
    }

    /// Forces a scheme to https. Providers routinely return `http://` cover
    /// URLs; App Transport Security blocks those, and the cover would silently
    /// render as a placeholder instead of failing visibly.
    var upgradedToHTTPS: URL? {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return nil
        }
        guard components.scheme?.lowercased() == "http" else { return self }
        components.scheme = "https"
        return components.url
    }
}
