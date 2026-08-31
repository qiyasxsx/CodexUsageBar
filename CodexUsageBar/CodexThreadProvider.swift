import Foundation

enum ManagedThreadStatus: String, Codable {
    case notLoaded
    case idle
    case active
    case systemError
    case unknown
}

enum ManagedTurnStatus: String, Codable {
    case completed
    case interrupted
    case failed
    case inProgress
    case unknown
}

struct ManagedThread: Identifiable, Equatable {
    let id: String
    let name: String
    let cwd: String
    let projectID: String?
    let parentThreadID: String?
    let agentRole: String?
    let updatedAt: Date
    let status: ManagedThreadStatus
    let activeFlags: [String]
    let sourceKind: String

    init(
        id: String,
        name: String,
        cwd: String,
        projectID: String?,
        parentThreadID: String?,
        agentRole: String?,
        updatedAt: Date,
        status: ManagedThreadStatus,
        activeFlags: [String],
        sourceKind: String = "unknown"
    ) {
        self.id = id
        self.name = name
        self.cwd = cwd
        self.projectID = projectID
        self.parentThreadID = parentThreadID
        self.agentRole = agentRole
        self.updatedAt = updatedAt
        self.status = status
        self.activeFlags = activeFlags
        self.sourceKind = sourceKind
    }

    var projectKey: String {
        ProjectIdentity.key(forCWD: cwd)
    }

    var hasResolvedProjectIdentity: Bool {
        ProjectIdentity.isResolved(projectKey)
    }

    var isRootUserTask: Bool {
        parentThreadID == nil
            && agentRole == nil
            && !cwd.isEmpty
            && hasResolvedProjectIdentity
            && (sourceKind == "cli" || sourceKind == "vscode")
    }

    var needsUser: Bool {
        activeFlags.contains("waitingOnApproval") || activeFlags.contains("waitingOnUserInput")
    }

    func replacingStatus(_ status: ManagedThreadStatus) -> ManagedThread {
        ManagedThread(
            id: id,
            name: name,
            cwd: cwd,
            projectID: projectID,
            parentThreadID: parentThreadID,
            agentRole: agentRole,
            updatedAt: updatedAt,
            status: status,
            activeFlags: activeFlags,
            sourceKind: sourceKind
        )
    }
}

struct ManagedThreadCatalog: Sendable {
    let allThreads: [ManagedThread]
    let roots: [ManagedThread]
}

protocol CodexThreadProviding: Sendable {
    func fetchCatalog(limit: Int) async throws -> ManagedThreadCatalog
}

extension CodexThreadProviding {
    func listThreads(limit: Int = 100) async throws -> [ManagedThread] {
        try await fetchCatalog(limit: limit).allThreads
    }

    func listRootThreads(limit: Int = 100) async throws -> [ManagedThread] {
        try await fetchCatalog(limit: limit).roots
    }
}

final class CodexThreadProvider: CodexThreadProviding, @unchecked Sendable {
    private let client: CodexAppServerClient

    init(client: CodexAppServerClient) {
        self.client = client
    }

    func fetchCatalog(limit: Int = 100) async throws -> ManagedThreadCatalog {
        let pageSize = min(max(limit, 1), 100)
        let maximumThreads = 2_000
        var cursor: String?
        var seenCursors = Set<String>()
        var seenThreadIDs = Set<String>()
        var threads: [ManagedThread] = []

        repeat {
            var params = Self.threadListParams(limit: pageSize)
            if let cursor {
                params["cursor"] = cursor
            }
            let response = try await client.request(method: "thread/list", params: params)
            guard let rows = response["data"] as? [[String: Any]] else {
                throw AppServerClientError.malformedResponse
            }
            for row in rows {
                let thread = try Self.parseThread(row)
                if seenThreadIDs.insert(thread.id).inserted {
                    threads.append(thread)
                }
            }
            guard threads.count <= maximumThreads else {
                throw AppServerClientError.requestFailed("任务列表超过安全上限，已停止自动调度。")
            }

            cursor = Self.nullableString(response["nextCursor"])
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw AppServerClientError.malformedResponse
            }
        } while cursor != nil

        return ManagedThreadCatalog(
            allThreads: threads,
            roots: threads.filter(\.isRootUserTask)
        )
    }

    static func threadListParams(limit: Int) -> [String: Any] {
        [
            "archived": false,
            "limit": limit,
            "sortKey": "recency_at",
            "sortDirection": "desc",
            "useStateDbOnly": false
        ]
    }

    static func parseThread(_ row: [String: Any]) throws -> ManagedThread {
        guard let id = row["id"] as? String,
              isValidThreadID(id),
              let cwd = row["cwd"] as? String,
              let statusObject = row["status"] as? [String: Any],
              let rawStatus = statusObject["type"] as? String,
              let status = ManagedThreadStatus(rawValue: rawStatus)
        else {
            throw AppServerClientError.malformedResponse
        }

        let name = (row["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? bounded(row["preview"] as? String)
            ?? "未命名任务"
        guard let updatedValue = Self.number(row["updatedAt"]) else {
            throw AppServerClientError.malformedResponse
        }
        let updated = Date(timeIntervalSince1970: updatedValue)
        let activeFlags: [String]
        if let rawFlags = statusObject["activeFlags"] {
            guard let flags = rawFlags as? [String] else {
                throw AppServerClientError.malformedResponse
            }
            activeFlags = flags
        } else {
            activeFlags = []
        }

        return ManagedThread(
            id: id,
            name: name,
            cwd: cwd,
            projectID: nullableString(row["projectId"]),
            parentThreadID: nullableString(row["parentThreadId"]),
            agentRole: nullableString(row["agentRole"]),
            updatedAt: updated,
            status: status,
            activeFlags: activeFlags,
            sourceKind: sourceKind(row["source"])
        )
    }

    private static func sourceKind(_ value: Any?) -> String {
        if let value = value as? String {
            return value
        }
        if let value = value as? [String: Any], value.keys.count == 1 {
            return value.keys.first ?? "unknown"
        }
        return "unknown"
    }

    private static func bounded(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let firstLine = value.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? value
        return String(firstLine.prefix(80))
    }

    private static func nullableString(_ value: Any?) -> String? {
        guard !(value is NSNull) else { return nil }
        return value as? String
    }

    private static func number(_ value: Any?) -> TimeInterval? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        return nil
    }

    private static func isValidThreadID(_ value: String) -> Bool {
        value.range(of: #"^[0-9a-fA-F-]{36}$"#, options: .regularExpression) != nil
    }
}
