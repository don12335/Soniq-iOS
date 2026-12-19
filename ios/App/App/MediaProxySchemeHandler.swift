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
///
/// On iOS, AVFoundation often asks the scheme handler for media without a Range header.
/// A bare googlevideo download stalls and then resets, which cuts playback off. Those requests
/// are fetched as one closed byte range and answered with HTTP 200 plus Content-Length, which
/// is what the iOS media loader requires when it did not send Range.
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

        // Keep the signed googlevideo URL unchanged. A `range` query makes the server
        // report the chunk length as the whole file, and the media loader then refuses to play.
        var upstream = URLRequest(url: resolvedURL)
        upstream.timeoutInterval = 300
        if let encoded = query.first(where: { $0.name == "h" })?.value,
           let data = encoded.data(using: .utf8),
           let headers = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (name, value) in headers {
                upstream.setValue(value, forHTTPHeaderField: name)
            }
        }
        if let range = Self.clientRange(request) {
            upstream.setValue(range, forHTTPHeaderField: "Range")
        } else if resolvedURL.host?.hasSuffix("googlevideo.com") == true {
            // iOS media requests frequently omit Range. Ask for the whole file as one range
            // so googlevideo keeps sending past the first buffer.
            upstream.setValue(Self.fullRangeHeader(for: resolvedURL), forHTTPHeaderField: "Range")
        }
        return upstream
    }

    private static func clientRange(_ request: URLRequest) -> String? {
        guard let range = request.value(forHTTPHeaderField: "Range")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !range.isEmpty else { return nil }
        return range
    }

    private static func fullRangeHeader(for url: URL) -> String {
        if let total = clen(in: url.absoluteString), total > 0 {
            return "bytes=0-\(total - 1)"
        }
        return "bytes=0-"
    }

    private static func clen(in raw: String) -> Int? {
        guard let match = raw.range(of: "[?&]clen=([0-9]+)", options: .regularExpression) else { return nil }
        let piece = String(raw[match])
        return Int(piece.split(separator: "=").last ?? "")
    }

    private static func embeddedStreamURL(from schemeURL: URL) -> URL? {
        guard let query = URLComponents(url: schemeURL, resolvingAgainstBaseURL: false)?.queryItems,
              let target = query.first(where: { $0.name == "url" })?.value else { return nil }
        return URL(string: target)
    }

    private static func header(_ headers: [String: String], named name: String) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    private static func setHeader(_ headers: inout [String: String], name: String, value: String) {
        if let existing = headers.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            headers.removeValue(forKey: existing)
        }
        headers[name] = value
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
                guard let name = key as? String else { continue }
                let text: String
                if let string = value as? String {
                    text = string
                } else if let number = value as? NSNumber {
                    text = number.stringValue
                } else {
                    continue
                }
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
            if Self.header(headers, named: "Content-Type") == nil {
                headers["Content-Type"] = "audio/mp4"
            }

            let streamURL = Self.embeddedStreamURL(from: url)
            let total = streamURL.flatMap { Self.clen(in: $0.absoluteString) }
            var status = http.statusCode
            // iOS media loads that omitted Range must see a normal 200 with a length.
            // A 206 here makes AVFoundation reject the source.
            if Self.clientRange(schemeTask.request) == nil, status == 206 || status == 200 {
                status = 200
                headers = headers.filter { $0.key.caseInsensitiveCompare("Content-Range") != .orderedSame }
                if Self.header(headers, named: "Content-Length") == nil, let total, total > 0 {
                    Self.setHeader(&headers, name: "Content-Length", value: String(total))
                }
            } else if Self.header(headers, named: "Content-Length") == nil,
                      let contentRange = Self.header(headers, named: "Content-Range"),
                      let length = Self.rangeLength(contentRange) {
                Self.setHeader(&headers, name: "Content-Length", value: String(length))
            }
            let proxied = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            schemeTask.didReceive(proxied ?? response)
        } else {
            schemeTask.didReceive(response)
        }
        completionHandler(.allow)
    }

    /// `bytes 10-20/100` is 11 bytes.
    private static func rangeLength(_ contentRange: String) -> Int? {
        let parts = contentRange.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let span = parts[1].split(separator: "/").first?.split(separator: "-")
        guard let span, span.count == 2, let start = Int(span[0]), let end = Int(span[1]), end >= start else { return nil }
        return end - start + 1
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
