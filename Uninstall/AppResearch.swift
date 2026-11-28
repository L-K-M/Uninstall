import Foundation

enum AppResearch {
    struct Profile: Equatable, Sendable {
        let title: String
        let publisher: String?
        let summary: String
        let sourceName: String
        let sourceURL: URL
    }

    enum Identification {
        case catalog(Profile)
        case summary(AIAppResearch.Summary, AIResearchProvider)
    }

    @MainActor
    static func identify(
        _ app: InstalledApp,
        lookupCatalog: (InstalledApp) async throws -> Profile? = { try await lookup($0) },
        summarize: () async throws -> (AIAppResearch.Summary, AIResearchProvider)
    ) async throws -> Identification {
        let profile: Profile?
        do {
            profile = try await lookupCatalog(app)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            profile = nil
        }

        try Task.checkCancellation()
        if let profile { return .catalog(profile) }
        let (summary, provider) = try await summarize()
        return .summary(summary, provider)
    }

    static func lookup(
        _ app: InstalledApp,
        load: @Sendable (URL) async throws -> Data? = fetch
    ) async throws -> Profile? {
        guard let identifier = app.bundleIdentifier, (1...255).contains(identifier.count),
              identifier.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) })
        else { return nil }

        let nameToken = caskToken(app.name)
        let idToken = caskToken(identifier.split(separator: ".").last.map(String.init) ?? "")
        var sources: [Source] = [.appStore]
        if !nameToken.isEmpty { sources.append(.homebrew(nameToken)) }
        if !idToken.isEmpty, idToken != nameToken { sources.append(.homebrew(idToken)) }

        var failure: (any Error)?
        for source in sources {
            try Task.checkCancellation()
            guard let url = source.lookupURL(identifier: identifier) else { continue }
            do {
                if let data = try await load(url),
                   let profile = try source.profile(from: data, app: app, identifier: identifier) {
                    try Task.checkCancellation()
                    return profile
                }
            } catch {
                try Task.checkCancellation()
                failure = error
            }
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        return nil
    }

    private enum Source {
        case appStore
        case homebrew(String)

        func lookupURL(identifier: String) -> URL? {
            var url = URLComponents()
            url.scheme = "https"
            switch self {
            case .appStore:
                url.host = "itunes.apple.com"
                url.path = "/lookup"
                url.queryItems = [
                    URLQueryItem(name: "bundleId", value: identifier),
                    URLQueryItem(name: "entity", value: "macSoftware"),
                ]
            case .homebrew(let token):
                url.host = "formulae.brew.sh"
                url.path = "/api/cask/\(token).json"
            }
            return url.url
        }

        func profile(from data: Data, app: InstalledApp, identifier: String) throws -> Profile? {
            let decoder = JSONDecoder()
            switch self {
            case .appStore:
                let response = try decoder.decode(StoreResponse.self, from: data)
                for listing in response.results where listing.kind == "mac-software"
                    && listing.bundleId?.caseInsensitiveCompare(identifier) == .orderedSame {
                    guard let id = listing.trackId, id > 0, let title = clean(listing.trackName),
                          let summary = clean(listing.description, limit: 700),
                          let url = URL(string: "https://apps.apple.com/app/id\(id)") else { continue }
                    return Profile(title: title, publisher: clean(listing.sellerName),
                                   summary: summary, sourceName: "Mac App Store", sourceURL: url)
                }
                return nil
            case .homebrew(let token):
                let cask = try decoder.decode(Cask.self, from: data)
                guard cask.matches(identifier: identifier, bundleName: app.url.lastPathComponent),
                      let summary = clean(cask.desc, limit: 700),
                      let url = URL(string: "https://formulae.brew.sh/cask/\(token)") else { return nil }
                let title = cask.name.lazy.compactMap { clean($0) }.first ?? app.name
                return Profile(title: title, publisher: nil, summary: summary,
                               sourceName: "Homebrew", sourceURL: url)
            }
        }
    }

    private struct StoreResponse: Decodable {
        struct Listing: Decodable {
            let bundleId: String?
            let kind: String?
            let trackId: Int?
            let trackName: String?
            let sellerName: String?
            let description: String?
        }

        let results: [Listing]
    }

    private struct Cask: Decodable {
        struct Artifact: Decodable {
            let app: [String]?
            let uninstall: [Directive]?
            let zap: [Directive]?
        }

        struct Directive: Decodable {
            let quit: [String]
            let trash: [String]

            private enum CodingKeys: String, CodingKey {
                case quit
                case trash
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                quit = Self.strings(in: container, at: .quit)
                trash = Self.strings(in: container, at: .trash)
            }

            private static func strings(in container: KeyedDecodingContainer<CodingKeys>, at key: CodingKeys) -> [String] {
                if let list = try? container.decode([String].self, forKey: key) { return list }
                if let value = try? container.decode(String.self, forKey: key) { return [value] }
                return []
            }
        }

        let name: [String]
        let desc: String?
        let artifacts: [Artifact]

        func matches(identifier: String, bundleName: String) -> Bool {
            if artifacts.contains(where: { artifact in
                artifact.uninstall?.contains { directive in
                    directive.quit.contains { $0.caseInsensitiveCompare(identifier) == .orderedSame }
                } == true
            }) {
                return true
            }

            // Some casks publish the identifier only in their preferences path.
            let preferences = "~/Library/Preferences/\(identifier).plist"
            return artifacts.contains { $0.app?.first?.caseInsensitiveCompare(bundleName) == .orderedSame }
                && artifacts.contains { artifact in
                    artifact.zap?.contains { directive in
                        directive.trash.contains { $0.caseInsensitiveCompare(preferences) == .orderedSame }
                    } == true
                }
        }
    }

    private static func caskToken(_ name: String) -> String {
        name.prefix(100).lowercased()
            .split { !$0.isASCII || !($0.isLetter || $0.isNumber) }
            .joined(separator: "-")
    }

    private static func clean(_ text: String?, limit: Int = 120) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        guard text.count > limit else { return text }
        let prefix = text.prefix(limit)
        let end = prefix.lastIndex(where: \.isWhitespace) ?? prefix.endIndex
        return prefix[..<end].trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session = makeSession(requestTimeout: 6, resourceTimeout: 8)

    static func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    private static func fetch(_ url: URL) async throws -> Data? {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw URLError(.badServerResponse) }
        if status == 404 { return nil }
        guard status == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
