import AppKit

@MainActor
final class AppAPICatalog {
    let apps: [RegisteredAppAPI]
    let approved: [RegisteredAppAPI]
    let keys: Set<String>
    private var tools: [String: RegisteredAppAPI] = [:]

    init(_ apps: [RegisteredAppAPI]) {
        self.apps = apps
        approved = apps.filter(\.approved)
        keys = Set(approved.map(\.approvalKey))
        let counts = Dictionary(grouping: approved, by: { $0.manifest.prefix }).mapValues(\.count)
        let lengths = Set(counts.keys.map(\.count))
        for app in approved {
            let prefix = app.manifest.prefix
            guard counts[prefix] == 1 else { continue }
            for tool in app.manifest.tools {
                let name = prefix + tool
                // App IDs can contain "__". Retain the old fail-closed prefix rule.
                if !lengths.contains(where: { $0 != prefix.count && counts[String(name.prefix($0))] != nil }) {
                    tools[name] = app
                }
            }
        }
    }

    func target(_ name: String) -> RegisteredAppAPI? { tools[name] }
}

/// One snapshot per tunnel. Only a direct app call may reuse a previous snapshot.
@MainActor
final class AppAPICatalogCache {
    private var snapshot: AppAPICatalog?
    private var pagesRevision: UUID?
    private var registrationRevision: UUID?
    private var expires = ContinuousClock.Instant.now
    private let lifetime: Duration
    private let validate: (RegisteredAppAPI) -> Bool

    init(lifetime: Duration = .seconds(30),
         validate: @escaping (RegisteredAppAPI) -> Bool = { $0.isCurrentRegistration() }) {
        self.lifetime = lifetime
        self.validate = validate
    }

    func resolve(tool: String?, pagesRevision: UUID, discover: () -> [RegisteredAppAPI]) -> AppAPICatalog {
        if let tool, let snapshot, self.pagesRevision == pagesRevision,
           registrationRevision == RegisteredAppAPI.revision, expires > .now,
           let app = snapshot.target(tool), app.approved, validate(app) {
            return snapshot
        }
        let updated = AppAPICatalog(discover())
        self.pagesRevision = pagesRevision
        registrationRevision = RegisteredAppAPI.revision
        expires = .now.advanced(by: lifetime)
        snapshot = updated
        return updated
    }
}
