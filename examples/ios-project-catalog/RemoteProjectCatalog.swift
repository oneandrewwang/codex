// Reference data source shared by the Projects screen and new-chat picker.
// The caller supplies the host's supported project/list transport.
import Foundation
import Observation

struct SavedProject: Decodable, Equatable, Identifiable {
    struct Root: Decodable, Equatable {
        let path: String
    }
    let id: String
    let name: String
    let roots: [Root]
}

struct ProjectListRequest: Encodable {
    let cursor: String?
    let limit: Int
    let sortKey = "position"
    let sortDirection = "asc"
}

struct ProjectListPage: Decodable {
    let data: [SavedProject]
    let nextCursor: String?
}

@MainActor
@Observable
final class RemoteProjectCatalog {
    // Stable, non-secret identifiers supplied by the authenticated host picker.
    struct Scope: Equatable {
        let account: String
        let workspace: String
        let host: String
    }

    struct Snapshot: Equatable {
        let scope: Scope
        let projects: [SavedProject]
    }

    enum Outcome: Equatable {
        case committed
        case superseded
    }

    enum PageError: Error, Equatable {
        case invalidRequest
        case duplicateProject
        case repeatedCursor
        case pageLimitExceeded
    }

    // nil means no complete result. Only a non-nil snapshot can confirm zero rows.
    private(set) var snapshot: Snapshot?
    var scope: Scope? { snapshot?.scope }
    var projects: [SavedProject] { snapshot?.projects ?? [] }
    var isRefreshing: Bool { activeRequest != nil }
    private var activeRequest: UUID?

    // Call synchronously on sign-out, lost access and changes of active connection,
    // including when the new connection cannot request a catalog yet.
    func reset() {
        activeRequest = nil
        snapshot = nil
    }

    // The caller owns the transport task and may cancel it to save network work.
    // Already-issued requests may still return, so only the latest can commit.
    func refresh(
        for selected: Scope,
        pageSize: Int = 50,
        maxPages: Int = 1_000,
        list: @MainActor (ProjectListRequest) async throws -> ProjectListPage
    ) async throws -> Outcome {
        try Task.checkCancellation()
        guard pageSize > 0, UInt32(exactly: pageSize) != nil, maxPages > 0 else {
            throw PageError.invalidRequest
        }

        let request = UUID()
        activeRequest = request
        if scope != selected { snapshot = nil }
        defer {
            if activeRequest == request { activeRequest = nil }
        }

        var pending: [SavedProject] = []
        var seenIDs: Set<String> = []
        var cursors: Set<String> = []
        var cursor: String?
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let page: ProjectListPage
            do {
                page = try await list(ProjectListRequest(cursor: cursor, limit: pageSize))
            } catch {
                guard activeRequest == request else { return .superseded }
                try Task.checkCancellation()
                throw error
            }
            guard activeRequest == request else { return .superseded }
            try Task.checkCancellation()
            for project in page.data {
                guard seenIDs.insert(project.id).inserted else { throw PageError.duplicateProject }
                pending.append(project)
            }
            guard let next = page.nextCursor else {
                try Task.checkCancellation()
                snapshot = Snapshot(scope: selected, projects: pending)
                return .committed
            }
            guard cursors.insert(next).inserted else { throw PageError.repeatedCursor }
            cursor = next
        }
        // Never publish a prefix as though it were the entire project list.
        throw PageError.pageLimitExceeded
    }
}
