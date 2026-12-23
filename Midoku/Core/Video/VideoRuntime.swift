import AidokuRunner
import Foundation
import JavaScriptCore

/// Runs one video module's script. Everything touching JavaScript stays on the runtime's own queue.
final class MCVideoRuntime: @unchecked Sendable {
    private let module: MCVideoModule
    private let queue: DispatchQueue
    private var context: JSContext?
    private var timers = Set<Int>()
    private var nextTimer = 1

    private static let timeout: TimeInterval = 75
    /// Lets a fetch that asked not to follow redirects see the redirect itself.
    private static let noRedirects = RedirectBlocker()

    init(module: MCVideoModule, script: String) throws {
        self.module = module
        queue = DispatchQueue(label: "Midoku.video.\(module.name)", qos: .userInitiated)
        try queue.sync { try prepare(script) }
    }

    // MARK: Module functions

    func search(_ keyword: String) async throws -> [MCVideoResult] {
        var argument = keyword
        if !module.isAsync {
            guard let template = module.searchURL else { throw MCVideoError.badResult }
            let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? keyword
            argument = try await page(template.replacingOccurrences(of: "%s", with: encoded))
        }
        guard let items = try await call("searchResults", argument) as? [Any] else { throw MCVideoError.badResult }
        return results(items)
    }

    /// Rows for the Watch page. An extra of Midoku's format; Sora modules only search.
    func homeSections() async throws -> [MCVideoSection] {
        let value: Any?
        do {
            value = try await call("homeSections", "")
        } catch MCVideoError.missingFunction {
            return []
        }
        guard let rows = value as? [[String: Any]] else { return [] }
        return rows.enumerated().compactMap { index, row in
            let items = results(row["items"] as? [Any] ?? [])
            guard !items.isEmpty else { return nil }
            return MCVideoSection(id: "\(module.id)|\(index)", title: Self.text(row["title"]) ?? module.name, items: items)
        }
    }

    func details(_ href: String) async throws -> MCVideoDetails {
        let value = try await call("extractDetails", module.isAsync ? href : page(href))
        let object = (value as? [[String: Any]])?.first ?? value as? [String: Any] ?? [:]
        let details = MCVideoDetails(
            description: Self.text(object["description"]), aliases: Self.text(object["aliases"]), airdate: Self.text(object["airdate"])
        )
        guard MCVideoContentPolicy.allows(details.description, details.aliases) else { throw MCVideoError.blocked }
        return details
    }

    func episodes(_ href: String) async throws -> [MCVideoEpisode] {
        let value = try await call("extractEpisodes", module.isAsync ? href : page(href))
        guard let items = value as? [[String: Any]] else {
            if value == nil { return [] }
            throw MCVideoError.badResult
        }
        var seen = Set<String>()
        return items.compactMap { item in
            guard let href = Self.text(item["href"]), !href.isEmpty, seen.insert(href).inserted else { return nil }
            let number = (item["number"] as? NSNumber)?.doubleValue ?? Self.text(item["number"]).flatMap(Double.init)
            return MCVideoEpisode(href: href, number: number, title: Self.text(item["title"]))
        }
    }

    func playback(_ href: String) async throws -> MCVideoPlayback {
        let value = try await call("extractStreamUrl", module.isAsync ? href : page(href))
        let playback = MCVideoPlaybackParser(base: module.baseURL.flatMap(URL.init(string:))).parse(value)
        guard !playback.streams.isEmpty else { throw MCVideoError.noStream }
        return playback
    }

    // MARK: Reading results

    private func results(_ items: [Any]) -> [MCVideoResult] {
        var seen = Set<String>()
        return items.compactMap { item in
            guard let item = item as? [String: Any],
                  let href = Self.text(item["href"]), !href.isEmpty,
                  let title = Self.text(item["title"]), !title.isEmpty,
                  MCVideoContentPolicy.allows(title, href),
                  seen.insert(href).inserted
            else { return nil }
            return MCVideoResult(moduleID: module.id, href: href, title: title, image: Self.text(item["image"]))
        }
    }

    static func text(_ value: Any?) -> String? {
        switch value {
            case let text as String: text.trimmingCharacters(in: .whitespacesAndNewlines)
            case let number as NSNumber: number.stringValue
            default: nil
        }
    }

    /// For modules that parse HTML they are given.
    private func page(_ address: String) async throws -> String {
        guard let url = URL(string: address, relativeTo: module.baseURL.flatMap(URL.init(string:)))?.absoluteURL else { throw MCVideoError.badAddress }
        let (data, response) = try await Self.fetch(URLRequest(url: url), followsRedirects: true)
        if response.statusCode >= 400 { throw MCVideoError.http(response.statusCode) }
        return Self.decode(data, charset: "utf-8")
    }

    // MARK: Calling

    /// Calls a function with one text argument. Modules answer with JSON text, an object, or a plain address.
    private func call(_ name: String, _ argument: String) async throws -> Any? {
        let result: String? = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                var finished = false
                let finish: (Result<String?, Error>) -> Void = { result in
                    // Always on the queue; a late answer after a timeout is dropped.
                    guard !finished else { return }
                    finished = true
                    continuation.resume(with: result)
                }
                guard let context = self.context, let invoke = context.objectForKeyedSubscript("__invoke") else {
                    return finish(.failure(MCVideoError.badResult))
                }
                let done: @convention(block) (JSValue?, JSValue?, Bool) -> Void = { value, error, missing in
                    if missing {
                        finish(.failure(MCVideoError.missingFunction(name)))
                    } else if let error, error.isString {
                        finish(.failure(MCVideoError.script(error.toString())))
                    } else {
                        finish(.success(value.flatMap { $0.isString ? $0.toString() : nil }))
                    }
                }
                invoke.call(withArguments: [name, argument, unsafeBitCast(done, to: AnyObject.self)])
                self.queue.asyncAfter(deadline: .now() + Self.timeout) { finish(.failure(MCVideoError.timedOut)) }
            }
        }
        guard let result = result?.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty, result != "null" else { return nil }
        if result.hasPrefix("{") || result.hasPrefix("[") || result.hasPrefix("\"") {
            guard let value = try? JSONSerialization.jsonObject(with: Data(result.utf8), options: .fragmentsAllowed) else { throw MCVideoError.badResult }
            return value
        }
        return result
    }

    // MARK: Setup

    private func prepare(_ script: String) throws {
        guard let context = JSContext(),
              let url = Bundle.main.url(forResource: "VideoRuntime", withExtension: "js"),
              let runtime = try? String(contentsOf: url, encoding: .utf8)
        else { throw MCVideoError.badResult }
        var failure: String?
        let name = module.name
        context.exceptionHandler = { _, exception in
            failure = exception?.toString()
            LogManager.logger.error("[\(name)] \(failure ?? "Script error")")
        }

        let log: @convention(block) (String) -> Void = { LogManager.logger.log("[\(name)] \($0)") }
        let atob: @convention(block) (String) -> String? = { text in
            var padded = text.filter { !$0.isWhitespace }
            while padded.count % 4 != 0 { padded += "=" }
            return Data(base64Encoded: padded).flatMap { String(data: $0, encoding: .isoLatin1) }
        }
        let btoa: @convention(block) (String) -> String? = { $0.data(using: .isoLatin1)?.base64EncodedString() }
        let setTimer: @convention(block) (JSValue, Double) -> Int = { [weak self] callback, milliseconds in
            guard let self else { return 0 }
            let id = nextTimer
            nextTimer += 1
            timers.insert(id)
            queue.asyncAfter(deadline: .now() + max(0, min(milliseconds, 60_000)) / 1000) { [weak self] in
                guard let self, timers.remove(id) != nil else { return }
                callback.call(withArguments: [])
            }
            return id
        }
        let clearTimer: @convention(block) (Int) -> Void = { [weak self] id in self?.timers.remove(id) }
        let fetch: @convention(block) (String, [String: Any], String, JSValue, Bool, String, JSValue) -> Void = {
            [weak self] address, headers, method, body, followsRedirects, charset, callback in
            self?.fetch(address, headers: headers, method: method, body: body.isString ? body.toString() : nil,
                        followsRedirects: followsRedirects, charset: charset, callback: callback)
        }
        let hooks: [String: AnyObject] = [
            "__log": unsafeBitCast(log, to: AnyObject.self), "__atob": unsafeBitCast(atob, to: AnyObject.self),
            "__btoa": unsafeBitCast(btoa, to: AnyObject.self), "__setTimeout": unsafeBitCast(setTimer, to: AnyObject.self),
            "__clearTimeout": unsafeBitCast(clearTimer, to: AnyObject.self), "__fetch": unsafeBitCast(fetch, to: AnyObject.self)
        ]
        for (key, hook) in hooks { context.setObject(hook, forKeyedSubscript: key as NSString) }

        context.evaluateScript(runtime, withSourceURL: url)
        if let failure { throw MCVideoError.script(failure) }
        context.evaluateScript(script, withSourceURL: URL(string: module.scriptURL))
        if let failure { throw MCVideoError.script("The module's script has an error: \(failure)") }
        self.context = context
    }

    private func fetch(_ address: String, headers: [String: Any], method: String, body: String?,
                       followsRedirects: Bool, charset: String, callback: JSValue) {
        guard let url = URL(string: address, relativeTo: module.baseURL.flatMap(URL.init(string:)))?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased())
        else {
            callback.call(withArguments: [NSNull(), "Invalid address: \(address)"])
            return
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = method
        for (key, value) in headers { request.setValue("\(value)", forHTTPHeaderField: key) }
        if let body, !["GET", "HEAD"].contains(method) {
            request.httpBody = Data(body.utf8)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                let isJSON = body.hasPrefix("{") || body.hasPrefix("[")
                request.setValue(isJSON ? "application/json" : "application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            }
        }
        let prepared = request
        Task {
            var arguments: [Any]
            do {
                let (data, response) = try await Self.fetch(prepared, followsRedirects: followsRedirects)
                var fields: [String: String] = [:]
                for (key, value) in response.allHeaderFields { fields["\(key)"] = "\(value)" }
                arguments = [[
                    "status": response.statusCode, "url": response.url?.absoluteString ?? address,
                    "headers": fields, "body": Self.decode(data, charset: charset)
                ] as [String: Any], NSNull()]
            } catch {
                arguments = [NSNull(), error.localizedDescription]
            }
            let result = arguments
            // `self` keeps the script alive until its request is answered.
            self.queue.async { callback.call(withArguments: result) }
        }
    }

    /// Sends like any extension request: with the app's user agent and cookies, passing Cloudflare when asked.
    private static func fetch(_ request: URLRequest, followsRedirects: Bool) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw MCVideoError.badAddress }
        let request = await AidokuRunner.Source.modify(url: url, request: request)
        let (data, response) = try await URLSession.shared.data(for: request, delegate: followsRedirects ? nil : noRedirects)
        guard let http = response as? HTTPURLResponse else { throw MCVideoError.badResult }
        if CloudflareHandler.shared.shouldHandle(response: http, data: data) {
            let (data, response) = try await CloudflareHandler.shared.handle(request: request)
            guard let http = response as? HTTPURLResponse else { throw MCVideoError.badResult }
            return (data, http)
        }
        return (data, http)
    }

    private static func decode(_ data: Data, charset: String) -> String {
        let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        if encoding != kCFStringEncodingInvalidId {
            let native = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
            if let text = String(data: data, encoding: native) { return text }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }
}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// Reads what `extractStreamUrl` returns. Modules use several shapes: a plain address; an object with
/// `stream` or `streams`; streams as objects or as name, address, name, address…; subtitles likewise.
struct MCVideoPlaybackParser {
    let base: URL?

    func parse(_ value: Any?) -> MCVideoPlayback {
        if let object = value as? [String: Any] {
            let shared = headers(object["headers"])
            let streams = self.streams(object["streams"] ?? object["stream"] ?? object["url"], headers: shared)
            return MCVideoPlayback(streams: streams, subtitles: subtitles(object["subtitles"] ?? object["subtitle"]))
        }
        return MCVideoPlayback(streams: streams(value, headers: [:]), subtitles: [])
    }

    private func streams(_ value: Any?, headers shared: [String: String]) -> [MCVideoStream] {
        var found: [MCVideoStream] = []
        func add(_ address: String?, _ title: String?, _ headers: [String: String]) {
            guard let url = url(address), !found.contains(where: { $0.url == url }) else { return }
            found.append(MCVideoStream(url: url, title: title ?? "Stream \(found.count + 1)", headers: headers))
        }
        if let text = value as? String {
            add(text, nil, shared)
        } else if let object = value as? [String: Any] {
            add(address(in: object), MCVideoRuntime.text(object["title"]), shared.merging(headers(object["headers"])) { $1 })
        } else if let list = value as? [Any] {
            var title: String?
            for item in list {
                if let object = item as? [String: Any] {
                    let name = ["title", "name", "quality", "label"].lazy.compactMap { MCVideoRuntime.text(object[$0]) }.first
                    add(address(in: object), name, shared.merging(headers(object["headers"])) { $1 })
                } else if let text = item as? String {
                    if url(text) != nil { add(text, title, shared); title = nil } else { title = text }
                }
            }
        }
        return found
    }

    private func subtitles(_ value: Any?) -> [MCVideoSubtitle] {
        var found: [MCVideoSubtitle] = []
        func add(_ address: String?, _ title: String?) {
            guard let url = url(address), !found.contains(where: { $0.url == url }) else { return }
            found.append(MCVideoSubtitle(url: url, title: title ?? "Subtitles \(found.count + 1)"))
        }
        if let text = value as? String {
            add(text, nil)
        } else if let list = value as? [Any] {
            var title: String?
            for item in list {
                if let object = item as? [String: Any] {
                    add(address(in: object), ["label", "title", "language", "lang"].lazy.compactMap { MCVideoRuntime.text(object[$0]) }.first)
                } else if let text = item as? String {
                    if url(text) != nil { add(text, title); title = nil } else { title = text }
                }
            }
        }
        return found
    }

    private func address(in object: [String: Any]) -> String? {
        ["streamUrl", "url", "stream", "file", "src"].lazy.compactMap { MCVideoRuntime.text(object[$0]) }.first
    }

    private func headers(_ value: Any?) -> [String: String] {
        (value as? [String: Any] ?? [:]).compactMapValues { MCVideoRuntime.text($0) }
    }

    private func url(_ address: String?) -> URL? {
        guard var address = address?.trimmingCharacters(in: .whitespacesAndNewlines), !address.isEmpty else { return nil }
        if address.hasPrefix("//") { address = "https:" + address }
        guard address.hasPrefix("http") || address.hasPrefix("/") else { return nil }
        guard let url = URL(string: address, relativeTo: base)?.absoluteURL, ["http", "https"].contains(url.scheme) else { return nil }
        return url
    }
}
