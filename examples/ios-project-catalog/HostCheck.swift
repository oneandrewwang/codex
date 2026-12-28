// Optional macOS smoke test. Only start a CLI explicitly selected by the caller.
// Keep project metadata in memory and print only aggregate results.
import Foundation

private enum CheckError: Error {
    case invalidClient, disconnected, invalidResponse, unsupported, mismatch
}

@MainActor
private final class LocalHost {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 0

    init(executable: String) throws {
        guard executable.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: executable) else {
            throw CheckError.invalidClient
        }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server", "--listen", "stdio://"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    // Sequential line-delimited RPC for the smoke test, outside the UI layer.
    private func send(_ message: [String: Any]) throws {
        var line = try JSONSerialization.data(withJSONObject: message)
        line.append(10)
        try input.fileHandleForWriting.write(contentsOf: line)
    }

    private func call(_ method: String, _ params: Any) throws -> Data {
        nextID += 1
        try send(["id": nextID, "method": method, "params": params])
        while true {
            while !buffer.contains(10) {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { throw CheckError.disconnected }
                buffer.append(chunk)
            }
            guard let end = buffer.firstIndex(of: 10) else { throw CheckError.invalidResponse }
            let data = buffer[..<end]
            buffer.removeSubrange(...end)
            guard let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CheckError.invalidResponse
            }
            guard reply["method"] == nil, reply["id"] as? Int == nextID else { continue }
            if reply["error"] != nil { throw CheckError.unsupported }
            guard let result = reply["result"] as? [String: Any] else { throw CheckError.invalidResponse }
            return try JSONSerialization.data(withJSONObject: result)
        }
    }

    func initialize() throws {
        _ = try call("initialize", [
            "clientInfo": ["name": "project_catalog_check", "version": "1.0"],
            "capabilities": ["experimentalApi": true],
        ])
        try send(["method": "initialized", "params": [String: String]()])
    }

    private func page(_ params: Any) throws -> ProjectListPage {
        let data = try call("project/list", params)
        return try JSONDecoder().decode(ProjectListPage.self, from: data)
    }

    func list(_ request: ProjectListRequest) throws -> ProjectListPage {
        try page(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)))
    }

    // Read the default order independently, without the loader or explicit sort.
    func reference() throws -> [SavedProject] {
        var projects: [SavedProject] = []
        var params: [String: String] = [:]
        var seen: Set<String> = []
        for _ in 0..<1_000 {
            let result = try page(params)
            projects += result.data
            guard let cursor = result.nextCursor else { return projects }
            guard seen.insert(cursor).inserted else { throw CheckError.invalidResponse }
            params["cursor"] = cursor
        }
        throw CheckError.invalidResponse
    }
}

@main
@MainActor
struct HostCheck {
    static func main() async {
        guard CommandLine.arguments.count == 2 else {
            print("Usage: host-check /absolute/path/to/codex")
            exit(2)
        }
        do {
            let host = try LocalHost(executable: CommandLine.arguments[1])
            defer { host.close() }
            try host.initialize()
            let catalog = RemoteProjectCatalog()
            let scope = RemoteProjectCatalog.Scope(account: "test", workspace: "test", host: "local")
            let baseline = try host.reference()
            for size in [1, 5, 50] {
                var pages = 0
                let outcome = try await catalog.refresh(for: scope, pageSize: size) { request in
                    pages += 1
                    return try host.list(request)
                }
                guard outcome == .committed, catalog.scope == scope else { throw CheckError.mismatch }
                guard catalog.projects == baseline else { throw CheckError.mismatch }
                print("PASS limit \(size), \(pages) pages, \(baseline.count) projects")
            }
        } catch CheckError.unsupported {
            print("RPC rejected. Check that the app-server supports experimental project/list.")
            exit(1)
        } catch CheckError.mismatch {
            print("Catalog mismatch. Check for concurrent edits and retry.")
            exit(1)
        } catch {
            print("Host check failed. No project data printed.")
            exit(1)
        }
    }
}
