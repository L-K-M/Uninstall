import SwiftUI

extension Notification.Name {
    static let uninstallAIKeySaved = Notification.Name("UninstallAIKeySaved")
}

struct AIResearchSettings: View {
    @AppStorage(AIResearchProvider.preferenceKey) private var provider: AIResearchProvider = .openAI
    @State private var apiKey = ""
    @State private var keyIsSaved = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("AI Research") {
                Picker("Provider", selection: $provider) {
                    ForEach(AIResearchProvider.allCases) { provider in
                        Text(provider.name).tag(provider)
                    }
                }
                Text("Uninstall sends the selected app’s name and bundle ID to \(provider.name) for web search. Saving a key enables AI summaries when the catalogs can’t supply a description. API usage may be billed to your account.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SecureField(keyIsSaved ? "Replacement API key" : "\(provider.name) API key", text: $apiKey)
                HStack {
                    Button("Save API Key", action: save)
                        .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if keyIsSaved {
                        Button("Remove API Key", action: remove)
                    }
                }
                if keyIsSaved {
                    Label("API key saved in Keychain", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                }
                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                }
                if let url = provider.keysURL {
                    Link("Manage \(provider.name) API Keys", destination: url)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500)
        .onAppear(perform: refreshKeyStatus)
        .onChange(of: provider) {
            apiKey = ""
            refreshKeyStatus()
        }
        .onDisappear { apiKey = "" }
    }

    private func refreshKeyStatus() {
        do {
            keyIsSaved = try AIResearchKeychain.hasKey(for: provider)
            error = nil
        } catch {
            keyIsSaved = false
            self.error = error.localizedDescription
        }
    }

    private func save() {
        do {
            try AIResearchKeychain.save(apiKey, for: provider)
            apiKey = ""
            keyIsSaved = true
            error = nil
            NotificationCenter.default.post(name: .uninstallAIKeySaved, object: provider.rawValue)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func remove() {
        do {
            try AIResearchKeychain.remove(for: provider)
            keyIsSaved = false
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}
