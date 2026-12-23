import SwiftUI

/// Adds, updates, switches and removes video modules.
struct MCVideoModulesView: View {
    @ObservedObject private var store = MCVideoStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var isAdding = false
    @State private var isUpdating = false
    @State private var message: (text: String, failed: Bool)?
    @State private var removing: MCVideoModule?

    static let exampleAddress = "https://raw.githubusercontent.com/dreed-7896/Midoku/main/modules/internet-archive/module.json"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    addSection
                    if !store.modules.isEmpty { installed }
                    Text("A module runs its author's script and can contact any website. Add only modules you trust, for content you may watch. Midoku hides titles that sexualise minors.")
                        .font(.mdSystem(size: 12)).foregroundStyle(Color.mdText3)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .mdSheet("Video modules", count: store.modules.isEmpty ? nil : store.modules.count, onClose: { dismiss() })
        }
        .midokuAccent()
        .confirmationDialog("Remove \(removing?.name ?? "module")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) {
                if let removing { store.remove(removing) }
                removing = nil
            }
        } message: {
            Text("Saved titles and progress stay, and work again if you add it back.")
        }
    }

    private var addSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            MDSectionLabel(text: "Add by address")
            HStack(spacing: 8) {
                TextField("https://…/module.json", text: $address)
                    .font(.mdSystem(size: 15))
                    .foregroundStyle(Color.mdText)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit { add(address) }
                    .padding(.horizontal, 14)
                    .frame(height: 46)
                    .background(Color.mdS1)
                    .overlay(Rectangle().strokeBorder(Color.mdLine, lineWidth: 1))
                Button { add(address) } label: {
                    Group { if isAdding { MDSpinner(size: 14) } else { Text("Add") } }.frame(minWidth: 34)
                }
                .buttonStyle(MDGhostButtonStyle(small: false))
                .disabled(isAdding || address.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if store.module(Self.exampleAddress) == nil {
                Button("Add Internet Archive Cartoons (free, public)") { add(Self.exampleAddress) }
                    .buttonStyle(MDGhostButtonStyle())
                    .disabled(isAdding)
            }
            if let message {
                Text(message.text).font(.mdSystem(size: 13)).foregroundStyle(message.failed ? Color.mdAccent : Color.mdText2)
            }
        }
    }

    private var installed: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                MDSectionLabel(text: "Installed")
                Spacer()
                Button(isUpdating ? "Updating…" : "Update all") {
                    isUpdating = true
                    Task {
                        await store.updateModules(force: true)
                        isUpdating = false
                    }
                }
                .buttonStyle(MDGhostButtonStyle())
                .disabled(isUpdating)
            }
            VStack(spacing: 0) {
                ForEach(store.modules) { module in
                    row(module)
                    if module.id != store.modules.last?.id { Rectangle().fill(Color.mdLine).frame(height: 1) }
                }
            }
            .background(Color.mdS1)
            .overlay(Rectangle().strokeBorder(Color.mdLine, lineWidth: 1))
        }
    }

    private func row(_ module: MCVideoModule) -> some View {
        HStack(spacing: 12) {
            SourceImageView(source: nil, imageUrl: module.iconURL ?? "", width: 40, height: 40, placeholderSymbol: "play.rectangle")
                .frame(width: 40, height: 40).clipped()
            VStack(alignment: .leading, spacing: 2) {
                Text(module.name).font(.mdSystem(size: 15, weight: .medium)).foregroundStyle(Color.mdText)
                Text(["v\(module.version)", module.language, module.author].compactMap { $0 }.joined(separator: " · "))
                    .font(.mdSystem(size: 12)).foregroundStyle(Color.mdText3)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            Toggle(module.name, isOn: Binding(get: { module.enabled }, set: { store.setEnabled($0, module) })).labelsHidden()
            Button { removing = module } label: {
                Image(systemName: "trash").font(.system(size: 15)).foregroundStyle(Color.mdText3).frame(width: 40, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(module.name)")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: 60)
    }

    private func add(_ text: String) {
        guard !isAdding else { return }
        isAdding = true
        message = nil
        Task {
            do {
                let count = try await store.add(from: text)
                address = ""
                message = ("Added \(count) module\(count == 1 ? "" : "s").", false)
            } catch {
                message = (error.localizedDescription, true)
            }
            isAdding = false
        }
    }
}
