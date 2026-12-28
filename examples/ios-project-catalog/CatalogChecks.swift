import Foundation

private typealias Catalog = RemoteProjectCatalog
private enum Failure: Error { case transport }

// A real suspended Task, with no timing assumptions or sleeps.
@MainActor
private final class PausedFetch {
    typealias Reply = CheckedContinuation<ProjectListPage, any Error>
    let task: Task<Catalog.Outcome, any Error>
    private let reply: Reply

    init(_ catalog: Catalog, _ scope: Catalog.Scope) async {
        let (started, signal) = AsyncStream<Reply>.makeStream()
        task = Task { @MainActor in
            try await catalog.refresh(for: scope) { _ in
                try await withCheckedThrowingContinuation { (reply: Reply) in
                    signal.yield(reply)
                    signal.finish()
                }
            }
        }
        var pending = started.makeAsyncIterator()
        guard let handle = await pending.next() else { fatalError("Request never started") }
        reply = handle
    }

    func finish(_ result: Result<ProjectListPage, any Error>, expecting outcome: Catalog.Outcome) async throws {
        reply.resume(with: result)
        let actual = try await task.value
        precondition(actual == outcome)
    }
}

@main
@MainActor
struct CatalogChecks {
    private static func load(_ catalog: Catalog, _ scope: Catalog.Scope, _ page: ProjectListPage) async throws {
        let result = try await catalog.refresh(for: scope) { _ in page }
        precondition(result == .committed)
        precondition(catalog.snapshot == .init(scope: scope, projects: page.data))
        precondition(!catalog.isRefreshing)
    }

    private static func failLoad(_ catalog: Catalog, _ scope: Catalog.Scope) async throws {
        let before = catalog.snapshot
        let expected = before?.scope == scope ? before : nil
        do {
            _ = try await catalog.refresh(for: scope) { _ in
                precondition(catalog.isRefreshing && catalog.snapshot == expected)
                throw Failure.transport
            }
            fatalError("Expected failure")
        } catch Failure.transport {}
        precondition(!catalog.isRefreshing && catalog.snapshot == expected)
    }

    private static func cancelBeforeEntry(_ catalog: Catalog, _ scope: Catalog.Scope) async throws {
        let before = catalog.snapshot
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await catalog.refresh(for: scope) { _ in fatalError("Unexpected fetch") }
        }
        do {
            _ = try await task.value
            fatalError("Expected cancellation")
        } catch is CancellationError {}
        precondition(catalog.snapshot == before && catalog.isRefreshing)
    }

    static func main() async throws {
        let catalog = Catalog()
        let a = Catalog.Scope(account: "one", workspace: "test", host: "A")
        let b = Catalog.Scope(account: "one", workspace: "test", host: "B")
        let account = Catalog.Scope(account: "two", workspace: "test", host: "A")
        let workspace = Catalog.Scope(account: "one", workspace: "other", host: "A")
        let sample: [SavedProject] = (0..<12).map { index in
            var roots = [SavedProject.Root(path: "/example/folder-\(index)")]
            if index == 1 { roots.append(.init(path: "/example/folder-0")) }
            return SavedProject(id: "p\(index)", name: "Label \(11-index)", roots: roots)
        }
        let all = ProjectListPage(data: sample, nextCursor: nil)
        let none = ProjectListPage(data: [], nextCursor: nil)
        let revised = ProjectListPage(data: [sample[1], sample[0]], nextCursor: nil)
        let recent = (0..<25).map { index in
            let project = sample[index % 5]
            return (projectID: project.id, cwd: project.roots.last!.path)
        }
        var requests: [String?] = []
        let outcome = try await catalog.refresh(for: a, pageSize: 5, maxPages: 3) { query in
            precondition(query.sortKey == "position" && query.sortDirection == "asc")
            precondition(query.limit == 5 && catalog.snapshot == nil && catalog.isRefreshing)
            requests.append(query.cursor)
            switch query.cursor {
            case nil: return .init(data: Array(sample[0..<5]), nextCursor: "next")
            case "next": return .init(data: Array(sample[5..<10]), nextCursor: "last")
            case "last": return .init(data: Array(sample[10...]), nextCursor: nil)
            default: fatalError("Unknown cursor")
            }
        }
        precondition(requests == [nil, "next", "last"] && outcome == .committed)
        precondition(catalog.projects == sample && catalog.scope == a)
        let recentIDs = Set(recent.map { $0.projectID })
        let allIDs = Set(catalog.projects.map(\.id))
        precondition(Set(recent.map { $0.cwd }).count == 4 && recentIDs.count == 5)
        precondition(allIDs.isSuperset(of: recentIDs) && allIDs.subtracting(recentIDs).count == 7)
        print("PASS 12 saved projects across 5/5/2, four recent folders and seven inactive projects")

        let encoded = try JSONEncoder().encode(ProjectListRequest(cursor: "opaque", limit: 5))
        let json = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        precondition(json["sortKey"] as? String == "position" && json["sortDirection"] as? String == "asc")
        precondition(json["limit"] as? Int == 5 && json["cursor"] as? String == "opaque")
        let raw = #"{"data":[{"id":"p1","name":"Label 10","roots":[{"path":"/example/folder-1"},{"path":"/example/folder-0"}],"recencyAt":null}],"nextCursor":null}"#
        let decoded = try JSONDecoder().decode(ProjectListPage.self, from: Data(raw.utf8))
        precondition(decoded.data == [sample[1]] && decoded.nextCursor == nil)
        print("PASS wire format preserves custom label, ordered roots and null final cursor")

        let withGap = try await catalog.refresh(for: a) { request in
            if request.cursor == nil { return .init(data: [], nextCursor: "continue") }
            precondition(request.cursor == "continue")
            return all
        }
        precondition(withGap == .committed && catalog.projects == sample)
        print("PASS empty intermediate page with a next cursor")

        do {
            _ = try await catalog.refresh(for: a) { request in
                if request.cursor != nil { throw Failure.transport }
                return .init(data: [sample[5]], nextCursor: "next")
            }
            fatalError("Expected transport error")
        } catch Failure.transport {}
        precondition(catalog.projects == sample && !catalog.isRefreshing)
        print("PASS interrupted refresh retains last complete same-host snapshot")

        for other in [a, b] {
            try await load(catalog, a, all)
            let good = await PausedFetch(catalog, a)
            try await cancelBeforeEntry(catalog, other)
            try await good.finish(.success(revised), expecting: .committed)
            precondition(catalog.scope == a && catalog.projects == revised.data)
            print("PASS pre-cancelled request for host \(other.host) leaves the live fetch intact")
        }

        try await load(catalog, a, all)
        let cancelled = Task { @MainActor in
            try await catalog.refresh(for: a) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return none
            }
        }
        do {
            _ = try await cancelled.value
            fatalError("Expected cancellation")
        } catch is CancellationError {}
        precondition(catalog.projects == sample && !catalog.isRefreshing)
        print("PASS mid-flight cancellation retains same-scope data")

        do {
            _ = try await catalog.refresh(for: a) { request in
                .init(data: [], nextCursor: request.cursor == "x" ? "y" : "x")
            }
            fatalError("Expected a cursor cycle")
        } catch Catalog.PageError.repeatedCursor {}
        precondition(catalog.projects == sample)
        print("PASS two-step cursor loop rejected")

        for acrossPages in [false, true] {
            do {
                _ = try await catalog.refresh(for: a) { request in
                    if !acrossPages { return .init(data: [sample[0], sample[0]], nextCursor: nil) }
                    return .init(data: [sample[0]], nextCursor: request.cursor == nil ? "next" : nil)
                }
                fatalError("Expected duplicate project")
            } catch Catalog.PageError.duplicateProject {}
            precondition(catalog.projects == sample)
        }
        print("PASS duplicate IDs within and across pages rejected")

        var calls = 0
        do {
            _ = try await catalog.refresh(for: a, maxPages: 3) { _ in
                calls += 1
                return .init(data: [], nextCursor: "different-\(calls)")
            }
            fatalError("Expected page budget error")
        } catch Catalog.PageError.pageLimitExceeded {}
        precondition(calls == 3 && catalog.projects == sample)
        print("PASS endlessly changing cursors stop without publishing a partial list")
        for (size, pages) in [(0, 1), (Int.max, 1), (10, 0)] {
            do {
                _ = try await catalog.refresh(for: b, pageSize: size, maxPages: pages) { _ in fatalError() }
                fatalError("Expected input validation error")
            } catch Catalog.PageError.invalidRequest {}
        }
        precondition(catalog.projects == sample && catalog.scope == a)
        print("PASS invalid limits fail without invalidating the snapshot")

        let older = await PausedFetch(catalog, a)
        try await load(catalog, a, revised)
        try await older.finish(.success(all), expecting: .superseded)
        precondition(catalog.projects == revised.data)
        print("PASS older success after newer success reports superseded")
        let obsolete = await PausedFetch(catalog, a)
        try await failLoad(catalog, a)
        try await obsolete.finish(.success(all), expecting: .superseded)
        precondition(catalog.projects == revised.data)
        print("PASS older success after newer failure cannot overwrite the snapshot")
        let late = await PausedFetch(catalog, a)
        let newer = await PausedFetch(catalog, a)
        try await late.finish(.failure(Failure.transport), expecting: .superseded)
        precondition(catalog.isRefreshing && catalog.projects == revised.data)
        try await newer.finish(.success(all), expecting: .committed)
        precondition(catalog.projects == sample && !catalog.isRefreshing)
        print("PASS older error cannot mark a newer fetch as finished")

        let oldHost = await PausedFetch(catalog, a)
        try await load(catalog, b, revised)
        try await oldHost.finish(.success(all), expecting: .superseded)
        precondition(catalog.scope == b && catalog.projects == revised.data)
        print("PASS late response from another host ignored")
        for (name, other) in [("workspace", workspace), ("account", account), ("host", b)] {
            try await load(catalog, a, all)
            try await failLoad(catalog, other)
            precondition(catalog.snapshot == nil && catalog.scope == nil && catalog.projects.isEmpty)
            print("PASS failed \(name) switch leaves neither stale rows nor a confirmed empty list")
        }

        try await load(catalog, b, none)
        precondition(catalog.scope == b && catalog.projects.isEmpty)
        print("PASS confirmed empty catalog is distinct from an unavailable catalog")

        try await load(catalog, a, all)
        let onLogout = await PausedFetch(catalog, a)
        catalog.reset()
        try await onLogout.finish(.success(all), expecting: .superseded)
        precondition(catalog.snapshot == nil && !catalog.isRefreshing)
        print("PASS sign-out invalidates suspended work")
    }
}
