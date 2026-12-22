import Foundation
import SQLite3

public struct AntigravitySchedule: Codable, Equatable, Sendable {
    let conversationID: String
    let step: Int
    let startedAt: Date
    let cron: String?
    let durationSeconds: Int?
    let remainingIterations: Int?
    let prompt: String
    var capturedThrough: Int?

    private struct Arguments: Decodable {
        let CronExpression: String?
        let DurationSeconds: Int?
        let MaxIterations: Int?
        let Prompt: String
    }

    static func inspect(cliDirectory: URL, conversationID: String) throws -> AntigravityBackgroundWork {
        try read(cliDirectory: cliDirectory, conversationID: conversationID, after: nil)
    }

    static func hasReplacement(for original: Self, cliDirectory: URL) throws -> Bool {
        // A replacement may have already fired or been cancelled while the pane was busy.
        let newer = try read(cliDirectory: cliDirectory, conversationID: original.conversationID, after: original.capturedThrough ?? original.step)
        return newer.schedules.contains { replacement in
            guard replacement.prompt == original.prompt, replacement.cron == original.cron else { return false }
            guard let duration = original.durationSeconds, let other = replacement.durationSeconds else { return true }
            let deadline = original.startedAt.addingTimeInterval(TimeInterval(duration))
            return duration == other || abs(replacement.startedAt.addingTimeInterval(TimeInterval(other)).timeIntervalSince(deadline)) < 5
        }
    }

    private static func read(
        cliDirectory: URL, conversationID: String, after: Int?, retryOnWAL: Bool = true
    ) throws -> AntigravityBackgroundWork {
        guard conversationID.wholeMatch(of: #/[a-zA-Z0-9_-]+/#) != nil else { throw CocoaError(.fileReadInvalidFileName) }
        let path = cliDirectory.appendingPathComponent("conversations/\(conversationID).db").path
        guard FileManager.default.fileExists(atPath: path) else { throw CocoaError(.fileReadNoSuchFile) }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // macOS SQLite can refuse a read-only WAL database with no sidecars.
        // Never ignore a live WAL, including one created during inspection.
        let wal = path + "-wal"
        let closed = !FileManager.default.fileExists(atPath: wal)
        let name = closed ? URL(fileURLWithPath: path).absoluteString + "?immutable=1" : path
        guard sqlite3_open_v2(name, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            if closed && retryOnWAL && FileManager.default.fileExists(atPath: wal) {
                return try read(cliDirectory: cliDirectory, conversationID: conversationID, after: after, retryOnWAL: false)
            }
            throw CocoaError(.fileReadUnknown)
        }
        // CortexStepStatus in agy 1.6.2: UNSPECIFIED=0, PENDING=1, RUNNING=2, DONE=3, INVALID=4,
        // CLEARED=5, CANCELED=6, ERROR=7, GENERATING=8, WAITING=9, HALTED=10, QUEUED=11, INTERRUPTED=12.
        let filter = after.map { "idx > \($0)" } ?? "(status IS NULL OR status NOT IN (3, 4, 5, 6, 7, 10, 12))"
        let sql = "SELECT idx, status, metadata, task_details, (SELECT max(idx) FROM steps) FROM steps WHERE task_details IS NOT NULL AND \(filter) ORDER BY idx"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            if closed && retryOnWAL && FileManager.default.fileExists(atPath: wal) {
                return try read(cliDirectory: cliDirectory, conversationID: conversationID, after: after, retryOnWAL: false)
            }
            throw CocoaError(.fileReadUnknown)
        }
        func blob(_ column: Int32) -> Data {
            guard let pointer = sqlite3_column_blob(statement, column) else { return Data() }
            return Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, column)))
        }

        var work = AntigravityBackgroundWork()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_DONE:
                if closed && FileManager.default.fileExists(atPath: wal) {
                    if retryOnWAL {
                        return try read(cliDirectory: cliDirectory, conversationID: conversationID, after: after, retryOnWAL: false)
                    }
                    throw CocoaError(.fileReadUnknown)
                }
                return work
            case SQLITE_ROW: break
            default:
                if closed && retryOnWAL && FileManager.default.fileExists(atPath: wal) {
                    return try read(cliDirectory: cliDirectory, conversationID: conversationID, after: after, retryOnWAL: false)
                }
                throw CocoaError(.fileReadUnknown)
            }
            guard sqlite3_column_type(statement, 1) == SQLITE_INTEGER else { throw CocoaError(.fileReadCorruptFile) }
            let status = sqlite3_column_int64(statement, 1)
            if after == nil && ![1, 2, 8, 9, 11].contains(status) { continue }
            let step = Int(sqlite3_column_int64(statement, 0))
            let metadata = try Fields(blob(2))
            let tool = try Fields(metadata.bytes[4] ?? Data())
            guard tool.bytes[2] == Data("schedule".utf8) else {
                // Only carry task references. Shell arguments can contain secrets or side effects.
                if after == nil { work.commands.append("\(conversationID)/task-\(step)") }
                continue
            }
            let task = try Fields(blob(3))
            guard let json = tool.bytes[3], let args = try? JSONDecoder().decode(Arguments.self, from: json),
                  !args.Prompt.isEmpty, (args.CronExpression != nil) != (args.DurationSeconds != nil),
                  args.CronExpression?.isEmpty != true, (args.DurationSeconds ?? 1) > 0,
                  (args.MaxIterations ?? 1) > 0,
                  let timestamp = task.bytes[8], let seconds = try Fields(timestamp).numbers[1] else {
                if after == nil && status != 2 {
                    work.commands.append("\(conversationID)/task-\(step)")
                    continue
                }
                throw CocoaError(.fileReadCorruptFile)
            }
            var remaining = args.MaxIterations
            if after == nil, args.DurationSeconds != nil || remaining != nil {
                guard let id = task.bytes[1], !id.isEmpty else {
                    if status != 2 {
                        work.commands.append("\(conversationID)/task-\(step)")
                        continue
                    }
                    throw CocoaError(.fileReadCorruptFile)
                }
                let delivered: Int
                do {
                    delivered = try tickCount(db, step: step, taskID: id)
                } catch {
                    if closed && retryOnWAL && FileManager.default.fileExists(atPath: wal) {
                        return try read(cliDirectory: cliDirectory, conversationID: conversationID, after: after, retryOnWAL: false)
                    }
                    throw error
                }
                if let limit = remaining { remaining = max(0, limit - delivered) }
                if remaining == 0 || (args.DurationSeconds != nil && delivered > 0) { continue }
            }
            work.schedules.append(Self(
                conversationID: conversationID, step: step, startedAt: Date(timeIntervalSince1970: Double(seconds)),
                cron: args.CronExpression, durationSeconds: args.DurationSeconds,
                remainingIterations: remaining, prompt: args.Prompt, capturedThrough: Int(sqlite3_column_int64(statement, 4))
            ))
        }
    }

    private static func tickCount(_ db: OpaquePointer?, step: Int, taskID: Data) throws -> Int {
        // agy sends each tick as a system message. Older versions omit the originating step reference.
        let sql = "SELECT count(*) FROM steps WHERE idx > ? AND step_type = 101 AND instr(step_payload, ?) > 0"
        var statement: OpaquePointer?
        let sender = Data("sender=".utf8) + taskID + Data(" ".utf8)
        return try sender.withUnsafeBytes { bytes in
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_bind_int64(statement, 1, Int64(step)) == SQLITE_OK,
                  sqlite3_bind_blob(statement, 2, bytes.baseAddress, Int32(bytes.count), nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }
}

// agy stores tool calls, task details and timestamps as nested protobuf messages.
private struct Fields {
    var bytes = [Int: Data]()
    var numbers = [Int: Int]()

    init(_ data: Data) throws {
        var input = data
        func varint() throws -> Int {
            var value = 0
            for shift in stride(from: 0, through: 56, by: 7) {
                guard let byte = input.popFirst() else { break }
                value |= Int(byte & 127) << shift
                if byte < 128 { return value }
            }
            throw CocoaError(.fileReadCorruptFile)
        }

        while !input.isEmpty {
            let key = try varint()
            let field = key >> 3
            let count: Int
            switch key & 7 {
            case 0:
                numbers[field] = try varint()
                continue
            case 1: count = 8
            case 2: count = try varint()
            case 5: count = 4
            default: throw CocoaError(.fileReadCorruptFile)
            }
            guard count <= input.count else { throw CocoaError(.fileReadCorruptFile) }
            if key & 7 == 2 { bytes[field] = input.prefix(count) }
            input = input.dropFirst(count)
        }
    }
}
