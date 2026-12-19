import Foundation
import WebKit

/// Streams remote audio for the web app's <audio> element through URLSession.
///
/// WebKit's media loader can't send the Origin/Referer/User-Agent headers YouTube's media
/// servers expect, so the web app points <audio> at
/// `soniq-media://stream?url=<https URL>&h=<JSON headers>` instead. Each request (including the
/// Range requests WebKit makes while buffering and seeking) is forwarded with those headers and
/// the response is passed back chunk by chunk, so playback starts as soon as data arrives and
/// nothing is written to disk.
final class MediaProxySchemeHandler: NSObject, WKURLSchemeHandler, URLSessionDataDelegate {
    static let scheme = "soniq-media"

    // delegate callbacks run on the main queue, the same thread WebKit calls start/stop on,
    // so the task maps below need no locking
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        // A throttled media response can pause longer than the default 60s gap.
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()
    private var schemeTasks: [Int: WKURLSchemeTask] = [:]
    private var dataTasks: [ObjectIdentifier: URLSessionDataTask] = [:]

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        if urlSchemeTask.request.httpMethod?.uppercased() == "OPTIONS", let url = urlSchemeTask.request.url {
            let headers = ["Access-Control-Allow-Origin": "*", "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
                           "Access-Control-Allow-Headers": "Range, Origin", "Access-Control-Max-Age": "86400"]
            if let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: headers) {
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didFinish()
            }
            return
        }
        guard let request = upstreamRequest(for: urlSchemeTask.request) else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let task = session.dataTask(with: request)
        schemeTasks[task.taskIdentifier] = urlSchemeTask
        dataTasks[ObjectIdentifier(urlSchemeTask)] = task
        task.resume()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        // WebKit stops tasks when it has buffered enough or the source changes; calling the
        // scheme task after this point would throw, so forget it before cancelling
        guard let task = dataTasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask)) else { return }
        schemeTasks.removeValue(forKey: task.taskIdentifier)
        task.cancel()
    }

    private func upstreamRequest(for request: URLRequest) -> URLRequest? {
        guard let url = request.url,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let target = query.first(where: { $0.name == "url" })?.value,
              let resolvedURL = URL(string: target),
              resolvedURL.scheme == "https" else { return nil }

        var targetURL = resolvedURL
        let clientRange = request.value(forHTTPHeaderField: "Range")
        if let ranged = Self.googlevideoURL(resolvedURL, rangeHeader: clientRange) {
            targetURL = ranged
        }

        var upstream = URLRequest(url: targetURL)
        upstream.timeoutInterval = 300
        if let encoded = query.first(where: { $0.name == "h" })?.value,
           let data = encoded.data(using: .utf8),
           let headers = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (name, value) in headers {
                upstream.setValue(value, forHTTPHeaderField: name)
            }
        }
        if let range = request.value(forHTTPHeaderField: "Range") {
            upstream.setValue(range, forHTTPHeaderField: "Range")
        }
        return upstream
    }

    /// googlevideo stalls a plain download after the first buffer. The byte range
    /// has to be the `range` query, including the first request that has no Range header.
    private static func googlevideoURL(_ url: URL, rangeHeader: String?) -> URL? {
        guard url.host?.hasSuffix("googlevideo.com") == true,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let total = components.queryItems?.first(where: { $0.name == "clen" })?.value.flatMap(Int.init)
        let spec: String
        if let rangeHeader, let parsed = byteRange(from: rangeHeader, total: total) {
            spec = parsed
        } else if let total, total > 0 {
            spec = "0-\(total - 1)"
        } else {
            return nil
        }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "range" }
        items.append(URLQueryItem(name: "range", value: spec))
        components.queryItems = items
        return components.url
    }

    /// `bytes=10-20` stays `10-20`. `bytes=10-` becomes `10-<clen-1>` when the length is known.
    private static func byteRange(from header: String, total: Int?) -> String? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6))
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let start = parts.first, !start.isEmpty else { return nil }
        if parts.count == 2, !parts[1].isEmpty { return "\(start)-\(parts[1])" }
        if let total, total > 0 { return "\(start)-\(total - 1)" }
        return "\(start)-"
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let schemeTask = schemeTasks[dataTask.taskIdentifier], let url = schemeTask.request.url else {
            completionHandler(.cancel)
            return
        }
        if let http = response as? HTTPURLResponse {
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                guard let name = key as? String, let text = value as? String else { continue }
                // URLSession already decoded the body
                if name.caseInsensitiveCompare("Content-Encoding") == .orderedSame { continue }
                headers[name] = text
            }
            // Crossfade routes this media through Web Audio; allow the app origin to use its samples.
            headers["Access-Control-Allow-Origin"] = "*"
            headers["Access-Control-Allow-Methods"] = "GET, HEAD, OPTIONS"
            headers["Access-Control-Allow-Headers"] = "Range, Origin"
            headers["Access-Control-Expose-Headers"] = "Content-Range, Content-Length, Accept-Ranges"
            headers["Accept-Ranges"] = "bytes"
            // A request with no Range header must look like a normal 200, even when
            // googlevideo answered the range query with 206.
            var status = http.statusCode
            if schemeTask.request.value(forHTTPHeaderField: "Range") == nil && status == 206 {
                status = 200
                headers = headers.filter { $0.key.caseInsensitiveCompare("Content-Range") != .orderedSame }
            }
            let proxied = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            schemeTask.didReceive(proxied ?? response)
        } else {
            schemeTask.didReceive(response)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        schemeTasks[dataTask.taskIdentifier]?.didReceive(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let schemeTask = schemeTasks.removeValue(forKey: task.taskIdentifier) else { return }
        dataTasks.removeValue(forKey: ObjectIdentifier(schemeTask))
        if let error = error {
            schemeTask.didFailWithError(error)
        } else {
            schemeTask.didFinish()
        }
    }
}
