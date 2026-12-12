import Foundation
import Testing

@testable import StickiesSyncKit

@Suite("Bounding the agent's log")
struct LogBoundTests {
    /// A fresh directory per test, holding a log of `bytes` bytes.
    private func log(bytes: Int) throws -> LogBound {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "LogBoundTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "StickiesSync.log", directoryHint: .notDirectory)
        try Data(repeating: UInt8(ascii: "x"), count: bytes).write(to: url)
        return LogBound(url: url, limit: 100)
    }

    private func contents(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    /// Opened the way `launchd` opens a job's StandardOutPath.
    private func appendingDescriptor(_ url: URL) -> Int32 {
        open(url.path(percentEncoded: false), O_WRONLY | O_APPEND)
    }

    @Test("A log under the limit is left alone")
    func underTheLimitIsUntouched() throws {
        let bound = try log(bytes: 100)

        #expect(try bound.enforce() == nil)
        #expect(try contents(bound.url).count == 100)
        #expect(FileManager.default.fileExists(atPath: bound.previousURL.path(percentEncoded: false)) == false)
    }

    @Test("A log past the limit is copied aside and emptied")
    func pastTheLimitIsRotated() throws {
        let bound = try log(bytes: 101)

        #expect(try bound.enforce() == LogBound.Rotation(bytes: 101))
        #expect(try contents(bound.url).isEmpty)
        #expect(try contents(bound.previousURL).count == 101)
    }

    @Test("The previous generation is replaced, not accumulated")
    func onlyOneGenerationIsKept() throws {
        let bound = try log(bytes: 101)
        try "older".write(to: bound.previousURL, atomically: true, encoding: .utf8)

        _ = try bound.enforce()

        #expect(try contents(bound.previousURL).count == 101)
    }

    @Test("A writer that held the file open keeps writing into it, from the start")
    func truncationKeepsTheOpenFile() throws {
        let bound = try log(bytes: 0)
        let descriptor = appendingDescriptor(bound.url)
        #expect(descriptor >= 0)
        defer { close(descriptor) }

        let before = Array("before the bound, and long enough to pass the limit of a hundred bytes. ".utf8)
        _ = before.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        _ = before.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        _ = try bound.enforce()

        let after = Array("after".utf8)
        _ = after.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }

        // The reason this type truncates instead of renaming: the descriptor
        // launchd holds must go on reaching the file the user reads, and with
        // O_APPEND its next write lands at the new end rather than leaving a
        // hole the size of what was removed.
        #expect(try contents(bound.url) == "after")
        #expect(try contents(bound.previousURL).hasPrefix("before the bound"))
    }

    @Test("A missing log is not an error")
    func missingLogIsNothingToDo() throws {
        let bound = try log(bytes: 0)
        try FileManager.default.removeItem(at: bound.url)

        #expect(try bound.enforce() == nil)
    }

    @Test("Only a descriptor open on the log itself counts as writing it")
    func ownershipIsByFileIdentity() throws {
        let bound = try log(bytes: 0)
        let other = try log(bytes: 0)

        let own = appendingDescriptor(bound.url)
        let elsewhere = appendingDescriptor(other.url)
        defer {
            close(own)
            close(elsewhere)
        }

        #expect(bound.isWritten(through: own))
        // A terminal run, or output redirected to a file the user chose, must
        // never be truncated by this.
        #expect(bound.isWritten(through: elsewhere) == false)
    }

    @Test("A log that does not exist is written through no descriptor")
    func missingLogIsNotOwned() throws {
        let bound = try log(bytes: 0)
        let descriptor = appendingDescriptor(bound.url)
        defer { close(descriptor) }
        try FileManager.default.removeItem(at: bound.url)

        #expect(bound.isWritten(through: descriptor) == false)
    }

    @Test("The previous generation sits beside the log, one suffix on")
    func previousIsNamedAfterTheLog() throws {
        let bound = try log(bytes: 0)

        #expect(bound.previousURL.lastPathComponent == "StickiesSync.log.1")
        #expect(bound.previousURL.deletingLastPathComponent() == bound.url.deletingLastPathComponent())
    }
}
