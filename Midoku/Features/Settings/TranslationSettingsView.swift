import SwiftUI
import Translation

struct TranslationSettingsView: View {
    @AppStorage(TranslationSettings.providerKey) private var provider = TranslationSettings.Provider.builtIn.rawValue
    @AppStorage(TranslationSettings.endpointKey) private var endpoint = TranslationSettings.defaultEndpoint
    @AppStorage(TranslationSettings.modelKey) private var model = TranslationSettings.defaultModel
    @AppStorage(TranslationSettings.mistralModelKey) private var mistralModel = TranslationSettings.defaultMistralModel
    @State private var apiKey = TranslationSettings.apiKey

    private var selected: TranslationSettings.Provider { .init(rawValue: provider) ?? .builtIn }

    var body: some View {
        Form {
            TranslationLanguageSection()

            Section {
                Picker("Model provider", selection: $provider) {
                    Text("Built-in (on device)").tag(TranslationSettings.Provider.builtIn.rawValue)
                    Text("Mistral AI").tag(TranslationSettings.Provider.mistral.rawValue)
                    Text("OpenAI compatible").tag(TranslationSettings.Provider.openAI.rawValue)
                }
            } footer: {
                Text("Built-in translation runs on this device and works offline once its languages are downloaded. Online providers send the text read from each page to their server.")
            }

            switch selected {
            case .builtIn:
                OnDeviceLanguagesSection()
            case .mistral:
                Section {
                    TextField("Model name", text: $mistralModel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    apiKeyField("API key")
                } header: {
                    Text("Mistral AI")
                } footer: {
                    Text("Create a key at console.mistral.ai. \(TranslationSettings.defaultMistralModel) is fast and inexpensive; mistral-large-latest gives more natural translations. The key is stored in this device's Keychain. The text read from a page is sent to Mistral when you translate it.")
                }
            case .openAI:
                Section {
                    TextField("Chat completions URL", text: $endpoint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("Model name", text: $model)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    apiKeyField("API key (optional for local servers)")
                } header: {
                    Text("OpenAI compatible API")
                } footer: {
                    Text("Enter the full /v1/chat/completions URL. The key is stored in this device's Keychain. The text read from a page is sent to this server when you translate it.")
                }
            }
        }
        .navigationTitle("Translation")
        // Each provider has its own key; show the one for the selected provider.
        .onChange(of: provider) { _ in apiKey = TranslationSettings.apiKey(for: selected) }
    }

    private func apiKeyField(_ title: String) -> some View {
        SecureField(title, text: $apiKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .onChange(of: apiKey) { TranslationSettings.saveAPIKey($0, for: selected) }
    }
}

/// The language dialogue is read in and the one it's translated into. Shown in Settings and in the
/// reader's translation options.
struct TranslationLanguageSection: View {
    @AppStorage(TranslationSettings.sourceLanguageKey) private var source = TranslationSettings.automatic
    @AppStorage(TranslationSettings.targetLanguageKey) private var target = TranslationSettings.defaultTargetLanguage
    @AppStorage(TranslationSettings.providerKey) private var provider = TranslationSettings.Provider.builtIn.rawValue
    @State private var autoTranslate = TranslationSettings.autoTranslate

    var body: some View {
        Section {
            Toggle("Translate pages as you read", isOn: Binding(
                get: { autoTranslate },
                set: {
                    autoTranslate = $0
                    UserDefaults.standard.set($0, forKey: TranslationSettings.autoTranslateKey)
                }
            ))
            Picker("Translate from", selection: $source) {
                Text(TranslationSettings.displayName(TranslationSettings.automatic)).tag(TranslationSettings.automatic)
                ForEach(TranslationSettings.sourceLanguages, id: \.self) { Text(TranslationSettings.displayName($0)).tag($0) }
            }
            Picker("Translate into", selection: $target) {
                ForEach(TranslationSettings.targetLanguages, id: \.self) { Text(TranslationSettings.displayName($0)).tag($0) }
            }
        } header: {
            Text("Languages")
        } footer: {
            Text((autoTranslate ? "While translation is on, each page translates as it comes into view. " : "Tap translate in the reader's translation bar for each page. ")
                 + (source == TranslationSettings.automatic
                    ? "Detect reads Japanese, Korean, Chinese and English and works out each page's language; pick the language when you know it for more accurate reading."
                    : "Only \(TranslationSettings.displayName(source)) text is read from pages."))
        }
        .onChange(of: provider) { _ in autoTranslate = TranslationSettings.autoTranslate }
    }
}

private struct LanguageStatus: Identifiable {
    let source: String
    let readiness: OnDeviceTranslation.Readiness
    var id: String { source }
}

/// On-device languages: whether the chosen pair is ready, and a button that asks the system to download it.
private struct OnDeviceLanguagesSection: View {
    @AppStorage(TranslationSettings.sourceLanguageKey) private var source = TranslationSettings.automatic
    @AppStorage(TranslationSettings.targetLanguageKey) private var target = TranslationSettings.defaultTargetLanguage
    @State private var statuses: [LanguageStatus] = []
    @State private var download: TranslationSession.Configuration?
    @State private var downloadQueue: [String] = []
    @State private var message: String?

    /// Detect checks the usual comic languages.
    private var sources: [String] {
        let pair = source == TranslationSettings.automatic ? ["ja", "ko", "zh-Hans", "en"] : [source]
        return pair.filter { !OnDeviceTranslation.sameLanguage(Locale.Language(identifier: $0), Locale.Language(identifier: target)) }
    }

    var body: some View {
        Section {
            ForEach(statuses) { item in
                HStack {
                    Text("\(TranslationSettings.displayName(item.source)) → \(TranslationSettings.displayName(target))")
                    Spacer()
                    switch item.readiness {
                        case .installed: Label("Ready", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        case .needsDownload: Text("Not downloaded").foregroundStyle(.secondary)
                        case .unsupported: Text("Not available").foregroundStyle(.secondary)
                    }
                }
                .font(.mdSubheadline)
            }
            if statuses.contains(where: { $0.readiness == .needsDownload }) {
                Button("Download languages", systemImage: "arrow.down.circle") {
                    downloadQueue = statuses.filter { $0.readiness == .needsDownload }.map(\.source)
                    startNextDownload()
                }
                .disabled(download != nil)
            }
            if let message { Text(message).font(.mdCaption).foregroundStyle(.secondary) }
        } header: {
            Text("On-device languages")
        } footer: {
            Text("Downloaded languages are shared with the Translate app and can be removed in the system Settings › Apps › Translate.")
        }
        .task(id: "\(source)>\(target)") { await reload() }
        .translationTask(download) { session in
            do {
                try await session.prepareTranslation()
            } catch {
                message = "Download didn't finish: \(error.localizedDescription)"
            }
            await reload()
            startNextDownload()
        }
    }

    private func reload() async {
        var result: [LanguageStatus] = []
        for code in sources {
            let readiness = await OnDeviceTranslation.readiness(from: Locale.Language(identifier: code), to: Locale.Language(identifier: target))
            result.append(LanguageStatus(source: code, readiness: readiness))
        }
        statuses = result
    }

    private func startNextDownload() {
        guard !downloadQueue.isEmpty else {
            download = nil
            return
        }
        let next = downloadQueue.removeFirst()
        message = nil
        download = TranslationSession.Configuration(source: Locale.Language(identifier: next), target: Locale.Language(identifier: target))
    }
}
