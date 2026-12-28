# A saved-project picker for Codex Remote

A recent chat page can tell a client which folders were active. It cannot enumerate every saved project. For example, two projects can share a folder, and a project with no chats will never appear in a chat page.

This standalone Swift 6 example demonstrates a client-side approach to [openai/codex#36040](https://github.com/openai/codex/issues/36040). It runs independently of the shipping iOS app and leaves the server unchanged.

## Run the synthetic checks

Use a Mac with Swift 6 and the Observation framework. From this directory, run the following in a shell. The default test uses only synthetic data and never starts Codex.

```sh
build="$(mktemp -d)"
swiftc -swift-version 6 -warnings-as-errors RemoteProjectCatalog.swift CatalogChecks.swift -o "$build/checks"
"$build/checks"
```

The 20 checks include a fixture with 12 saved projects and 25 recent chats. Only five project IDs and four distinct working folders appear in that chat sample. The picker still returns all 12 projects, in saved order, across pages of five, five and two. Other checks cover interrupted loads, overlapping requests, account changes and invalid pagination.

## Integrate the catalog

1. Share one observable [RemoteProjectCatalog](RemoteProjectCatalog.swift) between the Projects screen and the new-chat picker. Keep chat sections and recent conversations separate. A late chat response cannot replace project rows.
2. Check capabilities when connecting or reconnecting. The [host protocol](../../codex-rs/app-server-protocol/src/protocol/common.rs) currently gates `project/list` and `project/changed` behind experimental support. If the host cannot supply the catalog, surface that limitation. A recent-folder fallback should be labeled as such.
3. Pass the selected account, workspace and host as stable, non-secret identifiers. Bind the request closure to that same connection. Trigger a new refresh when the connection is ready, on pull-to-refresh and on `project/changed`.
4. Use the [server's project ID, name, roots and returned order](../../codex-rs/app-server-protocol/src/protocol/v2/project.rs). A chat with a missing assignment and a folder shared by two projects needs separate reconciliation. Avoid guessing its parent from the folder name.

The call site below uses an illustrative transport method.

```swift
let result = try await catalog.refresh(for: selectedScope) { request in
    try await connection.call("project/list", params: request)
}
guard result == .committed else { return }
// Both views observe catalog.snapshot.
```

The loader follows every cursor, including those on empty pages. It rejects duplicate IDs, cursor cycles and runaway pagination. The configurable 1,000-page safety limit raises an error without displaying a partial list.

A `nil` snapshot means no confirmed list is available. A committed snapshot with zero rows means the host returned an empty catalog. After a transient failure the caller can show a retry action alongside the last complete same-scope snapshot. Ignore superseded results. On sign-out, loss of access or a connection change, reset the catalog immediately and cancel the old transport tasks.

## Optional live comparison on macOS

[HostCheck.swift](HostCheck.swift) starts a separate local stdio app-server using the Codex executable you specify. It opts into experimental methods for that connection, initializes the protocol, and issues only project-list reads. It compares the default catalog with page sizes 1, 5 and 50 in memory. Output contains counts and status only. Use a trusted executable and an idle catalog to avoid concurrent edits.

```sh
swiftc -swift-version 6 -warnings-as-errors RemoteProjectCatalog.swift HostCheck.swift -o "$build/host-check"
"$build/host-check" /absolute/path/to/codex
```

## Remaining iOS validation

Deliver the recent-chat page before and after the project response. Confirm both pickers retain the same complete catalog after reconnects. Test a shared root, a renamed project, an empty project, a scope change during loading, and a host without the catalog method. The checks here validate the data source only.
