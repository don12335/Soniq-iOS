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

        // Keep the signed googlevideo URL unchanged. Adding a `range` query makes the
        // server report the chunk length as the whole file, and WebKit then refuses to play.
        var upstream = URLRequest(url: resolvedURL)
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
        } else if resolvedURL.host?.hasSuffix("googlevideo.com") == true {
            // A bare googlevideo download stalls after the first buffer.
            upstream.setValue(Self.fullRangeHeader(for: resolvedURL), forHTTPHeaderField: "Range")
        }
        return upstream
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

    private static func coversWholeFile(_ contentRange: String?) -> Bool {
        guard let contentRange else { return false }
        // bytes 0-1300630/1300631
        let parts = contentRange.split(separator: " ")
        guard parts.count == 2 else { return false }
        let bounds = parts[1].split(separator: "/")
        guard bounds.count == 2, let total = Int(bounds[1]), total > 0 else { return false }
        let span = bounds[0].split(separator: "-")
        guard span.count == 2, let start = Int(span[0]), let end = Int(span[1]) else { return false }
        return start == 0 && end == total - 1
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
            // A request with no Range header must look like a normal 200 when the
            // upstream range covered the whole file.
            var status = http.statusCode
            let contentRange = headers.first { $0.key.caseInsensitiveCompare("Content-Range") == .orderedSame }?.value
            if schemeTask.request.value(forHTTPHeaderField: "Range") == nil,
               status == 206,
               Self.coversWholeFile(contentRange) {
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
