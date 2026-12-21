import Foundation

/// Sends alerts to ntfy (phone push with photo) and/or a Slack incoming webhook.
enum Notifier {
    /// ntfy priority: 5 urgent (long buzz, breaks through Focus), 4 high, 3 default, 1 silent.
    static func send(title: String, message: String, image: Data?, priority: Int = 4,
                     completion: @escaping (String) -> Void) {
        let s = Settings.shared
        let group = DispatchGroup()
        var results: [String] = []
        let lock = NSLock()
        func record(_ r: String) { lock.lock(); results.append(r); lock.unlock() }

        if !s.ntfyTopic.isEmpty && !Settings.isValidTopic(s.ntfyTopic) {
            record("ntfy skipped (invalid topic)")
        } else if !s.ntfyTopic.isEmpty, let url = ntfyURL(server: s.ntfyServer, topic: s.ntfyTopic) {
            var req = URLRequest(url: url, timeoutInterval: 20)
            req.setValue(ascii(title), forHTTPHeaderField: "Title")
            req.setValue(String(min(5, max(1, priority))), forHTTPHeaderField: "Priority")
            req.setValue("rotating_light,computer", forHTTPHeaderField: "Tags")
            if !s.ntfyToken.isEmpty { req.setValue("Bearer \(ascii(s.ntfyToken))", forHTTPHeaderField: "Authorization") }
            if let image {
                req.httpMethod = "PUT"
                req.httpBody = image
                req.setValue("deskguard.jpg", forHTTPHeaderField: "Filename")
                req.setValue(ascii(message), forHTTPHeaderField: "Message")
            } else {
                req.httpMethod = "POST"
                req.httpBody = Data(message.utf8)
            }
            group.enter()
            deliver("ntfy", req) { record($0); group.leave() }
        }

        if !s.slackWebhook.isEmpty, let url = URL(string: s.slackWebhook), url.scheme == "https" {
            var req = URLRequest(url: url, timeoutInterval: 20)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let text = ":rotating_light: *\(title)*\n\(message)" + (image != nil ? "\n_Photo sent to ntfy._" : "")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text])
            group.enter()
            deliver("Slack", req) { record($0); group.leave() }
        }

        group.notify(queue: .main) {
            let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
            completion(results.isEmpty ? "No alert channel set up" : "\(time): " + results.joined(separator: ", "))
        }
    }

    /// Waits for the network to come back instead of failing at once with "offline".
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.waitsForConnectivity = true
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 120
        return URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }()

    /// Never follow redirects: they could carry the access token or the photo to another host.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Gaps between retries: about 15 minutes in all, enough to ride out sleep or a Wi-Fi drop.
    private static let retryDelays: [Double] = [5, 10, 20, 30, 60, 60, 120, 120, 240, 240]

    /// Sends one request, retrying network errors, HTTP 429 and 5xx. Keeps the Mac awake meanwhile.
    private static func deliver(_ name: String, _ req: URLRequest, attempt: Int = 0,
                                done: @escaping (String) -> Void) {
        if attempt == 0 { SleepGuard.hold() }
        session.dataTask(with: req) { _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let ok = err == nil && (200..<300).contains(code)
            let retryable = err != nil || code == 429 || code >= 500
            if !ok && retryable && attempt < retryDelays.count {
                let wait = retryDelays[attempt]
                EventLog.write("\(name) send failed (\(err?.localizedDescription ?? "HTTP \(code)")), retry \(attempt + 1) in \(Int(wait))s")
                DispatchQueue.global().asyncAfter(deadline: .now() + wait) {
                    deliver(name, req, attempt: attempt + 1, done: done)
                }
                return
            }
            SleepGuard.release()
            var result = outcome(name, resp, err)
            if ok && attempt > 0 { result += " after \(attempt) retr\(attempt == 1 ? "y" : "ies")" }
            done(result)
        }.resume()
    }

    private static func ntfyURL(server: String, topic: String) -> URL? {
        var base = server.trimmingCharacters(in: .whitespaces)
        while base.hasSuffix("/") { base.removeLast() }
        return validatedURL("\(base)/\(topic)")   // topic is validated to [A-Za-z0-9_-]
    }

    /// HTTPS to any host, or plain HTTP to this Mac only. Parsed, not prefix-matched:
    /// "http://localhost.example.com" or "http://localhost@example.com" start with
    /// "http://localhost" but go elsewhere in the clear.
    static func validatedURL(_ string: String) -> URL? {
        guard let c = URLComponents(string: string), let scheme = c.scheme?.lowercased(),
              let host = c.host?.lowercased(), !host.isEmpty,
              c.user == nil, c.password == nil, let url = c.url else { return nil }
        switch scheme {
        case "https": return url
        case "http": return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) ? url : nil
        default: return nil
        }
    }

    private static func outcome(_ name: String, _ resp: URLResponse?, _ err: Error?) -> String {
        if let err { return "\(name) failed (\(err.localizedDescription))" }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (200..<300).contains(code) ? "\(name) sent" : "\(name) failed (HTTP \(code))"
    }

    /// HTTP header values must be ASCII.
    private static func ascii(_ s: String) -> String {
        String(s.unicodeScalars.filter { $0.isASCII && $0.value >= 32 })
    }
}
