import Foundation

@main struct ServerLogCheck {
    static func main() {
        var log = ServerLogState()
        precondition(log.begin() == nil)
        log.reset(server: "A")
        let first = log.begin()!
        precondition(log.begin() == nil)
        log.complete(first, with: LogSample.populated.read(first))
        log.complete(first, with: .denied(permission: 24))
        precondition(log.entries.map(\.id) == [6, 5, 4])
        let second = log.begin()!
        precondition(second.cursor == 4)
        log.complete(second, with: .failed(message: "Retry later"))
        precondition(log.failed && log.failureMessage == "Retry later" && log.entries.count == 3)
        let retry = log.begin()!
        precondition(retry.cursor == 4 && retry != second && log.failureMessage == nil)
        log.complete(retry, with: LogSample.populated.read(retry))
        let last = log.begin()!
        precondition(last.cursor == 1)
        log.complete(last, with: LogSample.populated.read(last))
        precondition(log.entries.map(\.id) == [6,5,4,3,2,1,0] && log.finished && log.begin() == nil)

        log.reset(server: "A")
        let seed = log.begin()!
        log.complete(seed, with: LogSample.populated.read(seed))
        let stale = log.begin()!
        log.reset(server: "B")
        let fresh = log.begin()!
        log.complete(stale, with: LogSample.populated.read(stale))
        precondition(log.entries.isEmpty && log.pending == fresh)
        log.complete(fresh, with: LogSample.empty.read(fresh))
        precondition(log.finished && log.entries.isEmpty && !log.denied && !log.failed)
        log.reset(server: "B")
        let loading = log.begin()!
        log.complete(loading, with: LogSample.populated.read(loading))
        let older = log.begin()!
        log.complete(older, with: .page(ServerLogPage(entries: Array(log.entries.suffix(1)), olderCursor: 1)))
        precondition(log.entries.count == 3)
        let repeatedCursor = log.begin()!
        log.complete(repeatedCursor, with: .page(ServerLogPage(entries: [], olderCursor: 1)))
        precondition(log.failed)
        let blocked = log.begin()!
        log.complete(blocked, with: .denied(permission: 24))
        precondition(log.denied && log.deniedPermission == 24 && log.entries.isEmpty && log.begin() == nil)
        log.reset(server: "B")
        let seedB = log.begin()!
        log.complete(seedB, with: LogSample.populated.read(seedB))
        let oldConnection = log.begin()!
        log.reset(server: nil)
        log.complete(oldConnection, with: LogSample.populated.read(oldConnection))
        precondition(log.server == nil && log.entries.isEmpty && log.begin() == nil)
        log.reset(server: "B")
        let reconnected = log.begin()!
        log.complete(oldConnection, with: .denied(permission: nil))
        precondition(log.pending == reconnected && !log.denied)

        log.complete(reconnected, with: .page(.live(["A", "B", "B"], olderCursor: 500, following: [])))
        let liveOlder = log.begin()!
        precondition(liveOlder.cursor == 500)
        log.complete(liveOlder, with: .page(.live(["B", "B", "C", "C"], olderCursor: nil, following: log.entries)))
        precondition(log.entries.map(\.message) == ["A", "B", "B", "C", "C"])
        precondition(log.entries.map(\.id) == [0, 1, 2, 3, 4] && log.finished)
        checkFilters()
        print("Pagination, overlap, retries, empty, denied, disconnect, stale responses and log filters passed.")
    }

    private static func checkFilters() {
        var log = ServerLogState()
        log.reset(server: "A")
        let first = log.begin()!
        log.complete(first, with: .page(.live([
            "2026-11-28 09:00:00| INFO | Server |1| Client Café connected | from lobby",
            "2026-11-28 08:59:00| WARNING | Server |1| Client Café disconnected",
            "Unstructured client notice",
            "2026-11-28 08:58:00| INFO | |1| No category"
        ], olderCursor: 500, following: [])))
        var filter = ServerLogFilter(search: "  CAFE  ", level: "INFO", category: "Server")
        precondition(filter.matching(log.entries).map(\.id) == [0])
        precondition(log.entries[0].fields?.detail == "Client Café connected | from lobby")
        precondition(ServerLogFilter.options(in: log.entries, for: \.level, selection: nil) == ["INFO", "WARNING"])
        precondition(ServerLogFilter.options(in: log.entries, for: \.category, selection: nil) == ["Server"])
        precondition(ServerLogFilter(search: "client notice").matching(log.entries).map(\.id) == [2])
        precondition(ServerLogFilter(search: "from lobby").matching(log.entries).map(\.id) == [0])
        precondition(ServerLogFilter(search: "  ").matching(log.entries) == log.entries)

        filter.category = "VirtualServer"
        precondition(filter.matching(log.entries).isEmpty && log.entries.count == 4 && !log.finished)
        let older = log.begin()!
        precondition(older.cursor == 500)
        log.complete(older, with: .page(.live([
            "2026-11-28 08:00:00|INFO|VirtualServer|1|Café created",
            "2026-11-28 07:59:00|INFO|VirtualServer|1|Café updated"
        ], olderCursor: nil, following: log.entries)))
        precondition(filter.matching(log.entries).map(\.id) == [4, 5] && log.finished)
        precondition(ServerLogFilter.options(in: log.entries, for: \.category, selection: nil) ==
                     ["Server", "VirtualServer"])
        log.reset(server: "A")
        precondition(filter.matching(log.entries).isEmpty)
        precondition(ServerLogFilter.options(in: log.entries, for: \.category, selection: filter.category) ==
                     ["VirtualServer"])
    }
}
