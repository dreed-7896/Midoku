import CryptoKit
import Foundation
import SwiftUI

/// Video modules, saved titles and watch progress. Kept in user defaults under `Midoku.` so it is part
/// of backups; module scripts are files and are fetched again when missing.
@MainActor
final class MCVideoStore: ObservableObject {
    static let shared = MCVideoStore()

    private static let modulesKey = "Midoku.videoModules.v1"
    private static let entriesKey = "Midoku.videoLibrary.v1"

    @Published private(set) var modules: [MCVideoModule] = []
    @Published private(set) var entries: [String: MCVideoEntry] = [:]
    private var runtimes: [String: Task<MCVideoRuntime, Error>] = [:]
    private var updatedModulesAt: Date?
    private var restoreObserver: NSObjectProtocol?

    private init() {
        load()
        restoreObserver = NotificationCenter.default.addObserver(forName: .midokuAppStateRestored, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.runtimes = [:]
                self?.load()
            }
        }
    }

    private func load() {
        let defaults = UserDefaults.standard, decoder = JSONDecoder()
        modules = defaults.data(forKey: Self.modulesKey).flatMap { try? decoder.decode([MCVideoModule].self, from: $0) } ?? []
        let list = defaults.data(forKey: Self.entriesKey).flatMap { try? decoder.decode([MCVideoEntry].self, from: $0) } ?? []
        entries = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func saveModules() { UserDefaults.standard.set(try? JSONEncoder().encode(modules), forKey: Self.modulesKey) }
    private func saveEntries() { UserDefaults.standard.set(try? JSONEncoder().encode(Array(entries.values)), forKey: Self.entriesKey) }

    // MARK: Library

    var saved: [MCVideoEntry] {
        entries.values.filter(\.saved).sorted { ($0.newEpisodes > 0 ? 1 : 0, $0.lastWatchedAt ?? $0.addedAt) > ($1.newEpisodes > 0 ? 1 : 0, $1.lastWatchedAt ?? $1.addedAt) }
    }

    /// Started titles with something left to watch, latest first.
    var watching: [MCVideoEntry] {
        entries.values.filter { $0.lastWatchedAt != nil && $0.nextEpisode != nil }
            .sorted { ($0.lastWatchedAt ?? .distantPast) > ($1.lastWatchedAt ?? .distantPast) }
    }

    private func edit(_ title: MCVideoResult, _ change: (inout MCVideoEntry) -> Void) {
        var entry = entries[title.id] ?? MCVideoEntry(title: title)
        change(&entry)
        // Titles that are neither saved nor started aren't kept.
        entries[title.id] = entry.saved || entry.lastWatchedAt != nil ? entry : nil
        saveEntries()
    }

    func toggleSaved(_ title: MCVideoResult, details: MCVideoDetails?, episodes: [MCVideoEpisode]) {
        edit(title) {
            $0.saved.toggle()
            if $0.saved { $0.addedAt = .now }
            $0.details = details ?? $0.details
            if !episodes.isEmpty { $0.episodes = episodes }
        }
    }

    /// Keeps what a title's page loaded, for titles in the library.
    func remember(_ title: MCVideoResult, details: MCVideoDetails?, episodes: [MCVideoEpisode]) {
        guard entries[title.id] != nil else { return }
        edit(title) {
            $0.title.title = title.title
            $0.title.image = title.image ?? $0.title.image
            $0.details = details ?? $0.details
            if !episodes.isEmpty { $0.episodes = episodes }
            $0.newEpisodes = 0
            $0.checkedAt = .now
        }
    }

    func record(_ title: MCVideoResult, episode: MCVideoEpisode, episodes: [MCVideoEpisode], position: Double, duration: Double) {
        guard !AppSettings.general.incognitoMode.get(), duration.isFinite, duration > 0, position.isFinite else { return }
        edit(title) {
            $0.progress[episode.href] = MCVideoProgress(position: position, duration: duration, updatedAt: .now)
            $0.lastEpisode = episode.href
            $0.lastWatchedAt = .now
            if !episodes.isEmpty { $0.episodes = episodes }
        }
    }

    func setWatched(_ watched: Bool, episodes: [MCVideoEpisode], of title: MCVideoResult, all: [MCVideoEpisode]) {
        edit(title) {
            for episode in episodes {
                $0.progress[episode.href] = watched
                    ? MCVideoProgress(position: 1, duration: 1, updatedAt: .now) : nil
            }
            $0.episodes = all
            if watched, let last = episodes.last {
                $0.lastEpisode = last.href
                $0.lastWatchedAt = .now
            }
        }
    }

    /// Takes a title off Continue watching without unsaving it.
    func forgetProgress(_ title: MCVideoResult) {
        edit(title) { $0.progress = [:]; $0.lastEpisode = nil; $0.lastWatchedAt = nil }
    }

    /// Looks for new episodes of saved titles, each at most every six hours.
    func checkForNewEpisodes(force: Bool = false) async {
        let due = saved.filter { force || ($0.checkedAt ?? .distantPast) < .now.addingTimeInterval(-6 * 3600) }
        for entry in due {
            guard !Task.isCancelled else { return }
            guard let episodes = try? await runtime(for: entry.title.moduleID).episodes(entry.title.href), !episodes.isEmpty else { continue }
            guard entries[entry.id]?.saved == true else { continue }
            let known = Set(entry.episodes.map(\.href))
            let added = known.isEmpty ? 0 : episodes.filter { !known.contains($0.href) }.count
            edit(entry.title) {
                $0.episodes = episodes
                $0.newEpisodes += added
                $0.checkedAt = .now
            }
        }
    }

    // MARK: Modules

    var enabledModules: [MCVideoModule] { modules.filter(\.enabled) }
    func module(_ id: String) -> MCVideoModule? { modules.first { $0.id == id } }

    func setEnabled(_ enabled: Bool, _ module: MCVideoModule) {
        guard let index = modules.firstIndex(where: { $0.id == module.id }) else { return }
        modules[index].enabled = enabled
        saveModules()
    }

    func remove(_ module: MCVideoModule) {
        modules.removeAll { $0.id == module.id }
        runtimes[module.id] = nil
        try? FileManager.default.removeItem(at: Self.scriptFile(module.id))
        saveModules()
    }

    /// Adds what is at an address: one module, or a list of modules or of module addresses.
    /// Returns how many were added or updated.
    @discardableResult
    func add(from text: String) async throws -> Int {
        var address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Sora's share links carry the address as a parameter.
        if let components = URLComponents(string: address), !["http", "https"].contains(components.scheme?.lowercased()),
           let inner = components.queryItems?.first(where: { $0.name == "url" })?.value {
            address = inner
        }
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased()) else { throw MCVideoError.badAddress }
        let data = try await Self.download(url)
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw MCVideoError.notAModule }

        if let object = json as? [String: Any], object["scriptUrl"] != nil {
            try await install(data, id: url.absoluteString, at: url)
            return 1
        }
        let list = json as? [Any] ?? (json as? [String: Any]).flatMap { $0["modules"] as? [Any] } ?? []
        var added = 0
        var lastError: Error = MCVideoError.notAModule
        for item in list {
            do {
                if let object = item as? [String: Any], let script = object["scriptUrl"] as? String {
                    let id = (object["url"] as? String).flatMap { URL(string: $0, relativeTo: url)?.absoluteString }
                        ?? URL(string: script, relativeTo: url)?.absoluteString ?? script
                    try await install(JSONSerialization.data(withJSONObject: object), id: id, at: url)
                } else if let link = item as? String ?? (item as? [String: Any]).flatMap({ $0["url"] as? String ?? $0["manifestUrl"] as? String }),
                          let target = URL(string: link, relativeTo: url)?.absoluteURL {
                    try await install(Self.download(target), id: target.absoluteString, at: target)
                } else {
                    continue
                }
                added += 1
            } catch {
                lastError = error
            }
        }
        guard added > 0 else { throw lastError }
        return added
    }

    private func install(_ data: Data, id: String, at url: URL) async throws {
        guard let manifest = try? JSONDecoder().decode(MCVideoModule.Manifest.self, from: data),
              let scriptURL = URL(string: manifest.scriptUrl, relativeTo: url)?.absoluteURL
        else { throw MCVideoError.notAModule }
        var module = MCVideoModule(manifest: manifest, id: id, scriptURL: scriptURL)
        let script = String(decoding: try await Self.download(scriptURL), as: UTF8.self)
        // A script that doesn't even start is refused, keeping the version that worked.
        let runtime = try MCVideoRuntime(module: module, script: script)
        try Self.saveScript(script, for: id)
        if let index = modules.firstIndex(where: { $0.id == id }) {
            module.enabled = modules[index].enabled
            modules[index] = module
        } else {
            modules.append(module)
        }
        runtimes[id] = Task { runtime }
        saveModules()
    }

    /// Fetches newer versions of installed modules, at most twice a day unless forced.
    func updateModules(force: Bool = false) async {
        guard force || (updatedModulesAt ?? .distantPast) < .now.addingTimeInterval(-12 * 3600) else { return }
        updatedModulesAt = .now
        // Modules added from a list have no manifest of their own to check.
        for module in modules where module.id != module.scriptURL {
            guard let url = URL(string: module.id), let data = try? await Self.download(url),
                  let manifest = try? JSONDecoder().decode(MCVideoModule.Manifest.self, from: data),
                  force || manifest.version?.value != module.version
            else { continue }
            do { try await install(data, id: module.id, at: url) } catch {
                LogManager.logger.error("Couldn't update the video module \(module.name): \(error)")
            }
        }
    }

    func runtime(for id: String) async throws -> MCVideoRuntime {
        guard let module = module(id), module.enabled else { throw MCVideoError.moduleMissing }
        if let running = runtimes[id] { return try await running.value }
        let task = Task { () throws -> MCVideoRuntime in
            let script: String
            if let stored = try? String(contentsOf: Self.scriptFile(id), encoding: .utf8) {
                script = stored
            } else {
                guard let url = URL(string: module.scriptURL) else { throw MCVideoError.badAddress }
                script = String(decoding: try await Self.download(url), as: UTF8.self)
                try? Self.saveScript(script, for: id)
            }
            return try MCVideoRuntime(module: module, script: script)
        }
        runtimes[id] = task
        do {
            return try await task.value
        } catch {
            runtimes[id] = nil
            throw error
        }
    }

    private static func download(_ url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await URLSession.shared.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 { throw MCVideoError.http(status) }
        return data
    }

    private static func scriptFile(_ id: String) -> URL {
        let name = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VideoModules", isDirectory: true).appendingPathComponent("\(name).js")
    }

    private static func saveScript(_ script: String, for id: String) throws {
        let file = scriptFile(id)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: file, options: .atomic)
    }
}
