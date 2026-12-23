//
//  CloudflareHandler.swift
//  Midoku
//
//  Created by Skitty on 6/15/25.
//

import AidokuRunner
import SwiftSoup
import WebKit

/// Handles requests blocked by Cloudflare. The check first runs in a web view behind the app while a
/// banner at the top shows progress; most checks pass by themselves. Only when that doesn't work does
/// the page open for the user to complete.
actor CloudflareHandler {
    static let shared = CloudflareHandler()

    private let blockedStatusCodes: Set<Int> = [403, 429, 503]

    private struct ChallengeTask {
        let id: UUID
        let task: Task<Void, Error>
    }
    /// One check per host; every blocked request to that host waits for the same one.
    private var challenges: [String: ChallengeTask] = [:]
    /// Hosts whose check was dismissed or didn't help, and until when they are left alone, so a page of
    /// blocked requests can't open the check over and over.
    private var pausedUntil: [String: Date] = [:]

    private var isChallengeActive = false
    private var challengeWaiters: [CheckedContinuation<Void, Never>] = []

    enum HandleError: LocalizedError {
        case invalidRequest
        case missingParentView
        case timedOut
        case canceled
        case solveFailed

        var errorDescription: String? {
            switch self {
                case .invalidRequest: "The blocked request has no address."
                case .missingParentView: "Open Midoku to complete the Cloudflare check."
                case .timedOut, .solveFailed: "The Cloudflare check didn't pass. Try again later."
                case .canceled: "The Cloudflare check was dismissed. Refresh to try again."
            }
        }
    }

    nonisolated func shouldHandle(response: HTTPURLResponse, data: Data) -> Bool {
        // Cloudflare marks challenge pages with this header.
        if response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge" { return true }

        let server = response.value(forHTTPHeaderField: "Server")
        if !["cloudflare", "cloudflare-nginx"].contains(server?.lowercased()) {
            return false
        }
        if !blockedStatusCodes.contains(response.statusCode) {
            return false
        }

        guard let html = String(data: data, encoding: .utf8) else { return false }
        if html.contains("_cf_chl_opt") { return true }
        do {
            let doc = try SwiftSoup.parse(html)
            if try doc.getElementById("challenge-error-title") != nil {
                return true
            }
            if try doc.getElementById("challenge-error-text") != nil {
                return true
            }
        } catch {}
        return false
    }

    func handle(request: URLRequest) async throws -> (Data, URLResponse) {
        guard !MCRequestPurpose.thumbnail else { throw HandleError.canceled }
        guard let url = request.url, let host = url.host?.lowercased() else { throw HandleError.invalidRequest }
        if let until = pausedUntil[host], until > .now { throw HandleError.canceled }

        // Another request may have passed the check since this one was sent.
        if challenges[host] == nil, hasNewerClearance(for: url, than: request) {
            if let result = try? await retry(request, url: url) { return result }
        }

        do {
            try await awaitChallenge(for: request, host: host)
        } catch {
            if case HandleError.missingParentView = error {} else { pausedUntil[host] = .now.addingTimeInterval(60) }
            throw error
        }

        do {
            let result = try await retry(request, url: url)
            pausedUntil[host] = nil
            return result
        } catch let error as HandleError {
            // Passed, yet still blocked: asking again right away wouldn't change anything.
            pausedUntil[host] = .now.addingTimeInterval(60)
            throw error
        }
    }

    /// Forgets recent failures, e.g. when the user refreshes by hand.
    func resetPauses() { pausedUntil = [:] }

    private func hasNewerClearance(for url: URL, than request: URLRequest) -> Bool {
        guard let cookie = HTTPCookieStorage.shared.allCookies(for: url)?.first(where: { $0.name == "cf_clearance" }) else { return false }
        return request.value(forHTTPHeaderField: "Cookie")?.contains(cookie.value) != true
    }

    private func retry(_ request: URLRequest, url: URL) async throws -> (Data, URLResponse) {
        // The old clearance is still in the request's Cookie header; the current one replaces it.
        var request = request
        if let header = request.value(forHTTPHeaderField: "Cookie") {
            let kept = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("cf_clearance=") }
            request.setValue(kept.isEmpty ? nil : kept.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        }
        let (data, response) = try await URLSession.shared.data(for: AidokuRunner.Source.modify(url: url, request: request))
        if let response = response as? HTTPURLResponse, shouldHandle(response: response, data: data) {
            throw HandleError.solveFailed
        }
        return (data, response)
    }
}

extension CloudflareHandler {
    private func awaitChallenge(for request: URLRequest, host: String) async throws {
        if let challenge = challenges[host] {
            return try await challenge.task.value
        }
        let id = UUID()
        let task = Task {
            // Checks run one at a time: only one page can be shown to the user anyway.
            await self.acquire()
            defer { self.release() }
            try await CloudflareSolver(request: request, host: host).solve()
        }
        challenges[host] = .init(id: id, task: task)
        defer { if challenges[host]?.id == id { challenges[host] = nil } }
        try await task.value
    }

    private func acquire() async {
        guard !isChallengeActive else {
            await withCheckedContinuation { challengeWaiters.append($0) }
            return
        }
        isChallengeActive = true
    }

    private func release() {
        if !challengeWaiters.isEmpty {
            challengeWaiters.removeFirst().resume()
        } else {
            isChallengeActive = false
        }
    }
}

extension HTTPCookieStorage {
    func allCookies(for url: URL) -> [HTTPCookie]? {
        guard let host = url.host else { return nil }
        return cookies?.filter { $0.applies(to: host) }
    }
}

extension HTTPCookie {
    func applies(to host: String) -> Bool {
        let domain = domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let host = host.lowercased()
        return host == domain || host.hasSuffix("." + domain)
    }
}
