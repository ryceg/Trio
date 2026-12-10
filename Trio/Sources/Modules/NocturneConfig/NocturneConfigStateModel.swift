import Foundation

extension NocturneConfig {
    final class StateModel: BaseStateModel<Provider> {
        @Injected() private var keychain: Keychain!

        @Published var url = ""
        @Published var token = ""
        @Published var message = ""
        @Published var isConnecting = false
        @Published var isConnected = false
        /// The upload permissions the token lacked when it was connected.
        @Published var missingScopes: [NocturneUploadScope] = []

        override func subscribe() {
            let site = NocturneSite(keychain: keychain)
            url = site?.url.absoluteString ?? ""
            token = site?.token ?? ""
            isConnected = site != nil
            if let site {
                Task { await refreshMissingScopes(of: site) }
            }
        }

        /// The missing permissions are not stored, so they are checked again each time the
        /// screen opens; a token's permissions can also change after it was connected. The result
        /// is dropped when the site was disconnected or replaced while the check ran.
        @MainActor private func refreshMissingScopes(of site: NocturneSite) async {
            let result: Result<[NocturneUploadScope], Error>
            do {
                result = .success(try await site.checkConnection())
            } catch {
                result = .failure(error)
            }
            guard NocturneSite(keychain: keychain) == site else { return }
            switch result {
            case let .success(scopes):
                missingScopes = scopes
            case let .failure(error):
                warning(.nocturne, "Nocturne connection check failed", error: error)
                message = error.localizedDescription
            }
        }

        /// Checks the URL and token with Nocturne, and keeps them only when Nocturne accepts them.
        @MainActor func connect() async {
            guard let url = NocturneSite.normalizedURL(from: url) else {
                message = String(localized: "Enter the https URL of your Nocturne site.")
                return
            }
            let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty else {
                message = String(localized: "Enter an API token from your Nocturne site.")
                return
            }

            let site = NocturneSite(url: url, token: token)
            isConnecting = true
            message = ""
            defer { isConnecting = false }

            do {
                missingScopes = try await site.checkConnection()
            } catch {
                warning(.nocturne, "Nocturne connection check failed", error: error)
                message = error.localizedDescription
                return
            }

            keychain.setValue(url.absoluteString, forKey: Config.urlKey)
            keychain.setValue(token, forKey: Config.tokenKey)
            guard NocturneSite(keychain: keychain) == site else {
                warning(.nocturne, "The Nocturne URL and token could not be saved to the Keychain")
                message = String(localized: "The URL and token could not be saved. Try again.")
                return
            }
            self.url = url.absoluteString
            self.token = token
            isConnected = true
            Foundation.NotificationCenter.default.post(name: .nocturneSiteDidChange, object: nil)
            info(.nocturne, "Connected to Nocturne")
        }

        func disconnect() {
            keychain.removeObject(forKey: Config.urlKey)
            keychain.removeObject(forKey: Config.tokenKey)
            token = ""
            message = ""
            missingScopes = []
            isConnected = false
            Foundation.NotificationCenter.default.post(name: .nocturneSiteDidChange, object: nil)
            info(.nocturne, "Disconnected from Nocturne")
        }
    }
}
