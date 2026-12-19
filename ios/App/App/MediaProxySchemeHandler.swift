import Foundation
import WebKit

/// Streams remote audio for the web app's <audio> element through URLSession.
///
/// WebKit's media loader can't send the Origin/Referer/User-Agent headers YouTube's media
/// servers expect, so the web app points <audio> at
/// `soniq-media://stream?url=<https URL>&h=<JSON headers>` instead.
///
/// On this phone, googlevideo accepts the first stretch of Range requests and then answers
/// later Range requests with 403. Playback keeps its clock, but the speaker goes silent
/// around 45 seconds. Each requested span is therefore fetched with the `range` query in
/// closed chunks, and the reply WebKit sees is rebuilt with the real file length.
final class MediaProxySchemeHandler: NSObject, WKURLSchemeHandler {
    static let scheme = "soniq-media"
    private static let chunkSize = 512 * 1024

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 60 * 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()
    private var jobs: [ObjectIdentifier: Task<Void, Never>] = [:]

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
        let key = ObjectIdentifier(urlSchemeTask)
        let job = Task { [weak self] in
            guard let self else { return }
            await self.serve(urlSchemeTask)
            await MainActor.run {
                self.jobs.removeValue(forKey: key)
            }
        }
        jobs[key] = job
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        jobs.removeValue(forKey: key)?.cancel()
    }

    private func serve(_ schemeTask: WKURLSchemeTask) async {
        guard let parsed = Self.parse(schemeTask.request) else {
            await fail(schemeTask, URLError(.badURL))
            return
        }
        do {
            if parsed.hostIsGoogleVideo, let total = parsed.total, total > 0 {
                try await serveGoogleVideo(schemeTask, parsed: parsed, total: total)
            } else {
                try await servePassthrough(schemeTask, parsed: parsed)
            }
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            await fail(schemeTask, error)
        }
    }

    private func serveGoogleVideo(_ schemeTask: WKURLSchemeTask, parsed: ParsedRequest, total: Int) async throws {
        let span = Self.byteSpan(parsed.clientRange, total: total)
        let start = span.start
        let end = span.end
        var offset = start
        var sentResponse = false
        while offset <= end {
            try Task.checkCancellation()
            let chunkEnd = min(offset + Self.chunkSize - 1, end)
            let data = try await fetchChunk(parsed, start: offset, end: chunkEnd)
            if !sentResponse {
                let headers = Self.responseHeaders(
                    contentType: "audio/mp4",
                    contentLength: end - start + 1,
                    contentRange: parsed.clientRange == nil ? nil : "bytes \(start)-\(end)/\(total)",
                    partial: parsed.clientRange != nil
                )
                let status = parsed.clientRange == nil ? 200 : 206
                try await sendResponse(schemeTask, status: status, headers: headers)
                sentResponse = true
            }
            try await sendData(schemeTask, data)
            offset = chunkEnd + 1
        }
        try await finish(schemeTask)
    }

    private func servePassthrough(_ schemeTask: WKURLSchemeTask, parsed: ParsedRequest) async throws {
        var request = URLRequest(url: parsed.streamURL)
        request.timeoutInterval = 300
        for (name, value) in parsed.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let range = parsed.clientRange {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        var headers = Self.stringHeaders(http)
        headers["Access-Control-Allow-Origin"] = "*"
        headers["Accept-Ranges"] = "bytes"
        try await sendResponse(schemeTask, status: http.statusCode, headers: headers)
        try await sendData(schemeTask, data)
        try await finish(schemeTask)
    }

    private func fetchChunk(_ parsed: ParsedRequest, start: Int, end: Int) async throws -> Data {
        let ranged = Self.appendRangeQuery(parsed.streamURL, start: start, end: end)
        var lastError: Error = URLError(.badServerResponse)
        for _ in 0..<3 {
            try Task.checkCancellation()
            var request = URLRequest(url: ranged)
            request.timeoutInterval = 300
            for (name, value) in parsed.headers {
                request.setValue(value, forHTTPHeaderField: name)
            }
            do {
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let expected = end - start + 1
                if (status == 200 || status == 206), data.count == expected {
                    return data
                }
                lastError = URLError(.badServerResponse)
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw lastError
    }

    private struct ParsedRequest {
        let streamURL: URL
        let headers: [String: String]
        let clientRange: String?
        let total: Int?
        let hostIsGoogleVideo: Bool
    }

    private static func parse(_ request: URLRequest) -> ParsedRequest? {
        guard let url = request.url,
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let target = query.first(where: { $0.name == "url" })?.value,
              let streamURL = URL(string: target),
              streamURL.scheme == "https" else { return nil }
        var headers: [String: String] = [:]
        if let encoded = query.first(where: { $0.name == "h" })?.value,
           let data = encoded.data(using: .utf8),
           let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            headers = decoded
        }
        let range = request.value(forHTTPHeaderField: "Range")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedRequest(
            streamURL: streamURL,
            headers: headers,
            clientRange: (range?.isEmpty == false) ? range : nil,
            total: clen(in: streamURL.absoluteString),
            hostIsGoogleVideo: streamURL.host?.hasSuffix("googlevideo.com") == true
        )
    }

    /// Append `range` without rebuilding the signed query. Re-encoding the signature makes every request fail.
    private static func appendRangeQuery(_ url: URL, start: Int, end: Int) -> URL {
        let raw = url.absoluteString
        let spec = "range=\(start)-\(end)"
        let joined = raw.contains("?") ? "\(raw)&\(spec)" : "\(raw)?\(spec)"
        return URL(string: joined) ?? url
    }

    private static func byteSpan(_ header: String?, total: Int) -> (start: Int, end: Int) {
        guard let header else { return (0, total - 1) }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return (0, total - 1) }
        let spec = String(trimmed.dropFirst(6))
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let start = Int(parts.first ?? "0") ?? 0
        let end: Int
        if parts.count == 2, let parsedEnd = Int(parts[1]), parsedEnd >= start {
            end = min(parsedEnd, total - 1)
        } else {
            end = total - 1
        }
        return (max(0, start), max(start, end))
    }

    private static func clen(in raw: String) -> Int? {
        guard let match = raw.range(of: "[?&]clen=([0-9]+)", options: .regularExpression) else { return nil }
        return Int(raw[match].split(separator: "=").last ?? "")
    }

    private static func responseHeaders(contentType: String, contentLength: Int, contentRange: String?, partial: Bool) -> [String: String] {
        var headers = [
            "Content-Type": contentType,
            "Content-Length": String(contentLength),
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
            "Access-Control-Allow-Headers": "Range, Origin",
            "Access-Control-Expose-Headers": "Content-Range, Content-Length, Accept-Ranges",
        ]
        if partial, let contentRange {
            headers["Content-Range"] = contentRange
        }
        return headers
    }

    private static func stringHeaders(_ http: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            guard let name = key as? String else { continue }
            if name.caseInsensitiveCompare("Content-Encoding") == .orderedSame { continue }
            if let text = value as? String {
                headers[name] = text
            } else if let number = value as? NSNumber {
                headers[name] = number.stringValue
            }
        }
        return headers
    }

    private func sendResponse(_ schemeTask: WKURLSchemeTask, status: Int, headers: [String: String]) async throws {
        try Task.checkCancellation()
        guard let url = schemeTask.request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            throw URLError(.badServerResponse)
        }
        await MainActor.run {
            schemeTask.didReceive(response)
        }
    }

    private func sendData(_ schemeTask: WKURLSchemeTask, _ data: Data) async throws {
        try Task.checkCancellation()
        await MainActor.run {
            schemeTask.didReceive(data)
        }
    }

    private func finish(_ schemeTask: WKURLSchemeTask) async throws {
        try Task.checkCancellation()
        await MainActor.run {
            schemeTask.didFinish()
        }
    }

    private func fail(_ schemeTask: WKURLSchemeTask, _ error: Error) async {
        await MainActor.run {
            schemeTask.didFailWithError(error)
        }
    }
}
