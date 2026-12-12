import Foundation
import Testing

@testable import StickiesStore

@Suite("WriterLock")
struct WriterLockTests {
    private func withLockFile(_ body: (URL) throws -> Void) throws {
        let directory = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
            .appending(path: "WriterLock-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Deliberately not created: the lock makes its own directory.
        try body(directory.appending(path: "nested/writer.lock"))
    }

    @Test("Runs the body, then lets the next holder in, leaving the file empty")
    func holdsAndReleases() throws {
        try withLockFile { url in
            let lock = WriterLock(url: url, patience: 0)
            #expect(try lock.holding { 42 } == 42)
            try lock.holding {}
            let size = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.size]
            #expect(size as? Int == 0)
        }
    }

    @Test("A second holder is refused after its patience, and told who has it")
    func contentionNamesTheHolder() throws {
        try withLockFile { url in
            var announced: [WriterLock.Holder?] = []
            try WriterLock(url: url, patience: 0).holding {
                let error = #expect(throws: WriterLock.Busy.self) {
                    try WriterLock(url: url, patience: 0.2).holding(whileWaiting: { announced.append($0) }) {
                        Issue.record("ran while the lock was held")
                    }
                }
                #expect(error?.holder?.pid == getpid())
                #expect(error?.holder?.command.isEmpty == false)
                #expect(error.map { "\($0)" }?.contains("if pid \(getpid()) is stuck") == true)
            }
            #expect(announced.count == 1 && announced.first??.pid == getpid())
        }
    }

    @Test("A waiter gets the lock as soon as the holder lets go")
    func waiterProceeds() throws {
        try withLockFile { url in
            let held = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                try? WriterLock(url: url, patience: 0).holding {
                    held.signal()
                    release.wait()
                }
            }
            held.wait()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { release.signal() }

            let started = Date()
            var waited = false
            try WriterLock(url: url, patience: 10).holding(whileWaiting: { _ in waited = true }) {}
            #expect(waited)
            #expect(Date().timeIntervalSince(started) < 5)
        }
    }

    @Test("Another process's lock is honoured, and released by the kernel when it is killed")
    func anotherProcess() throws {
        try withLockFile { url in
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            // lockf(1) takes the same BSD flock(2) lock and writes nothing, so the
            // holder is unknown — which the refusal must survive.
            let holder = Process()
            holder.executableURL = URL(filePath: "/usr/bin/lockf")
            holder.arguments = ["-k", url.path(percentEncoded: false), "/bin/sleep", "60"]
            try holder.run()
            defer { if holder.isRunning { holder.terminate() } }

            let lock = WriterLock(url: url, patience: 0.2)
            var busy: WriterLock.Busy?
            for _ in 0..<50 where busy == nil {
                do { try lock.holding {}; Thread.sleep(forTimeInterval: 0.1) } catch let error as WriterLock.Busy {
                    busy = error
                }
            }
            #expect(busy != nil)
            #expect(busy?.holder == nil)

            kill(holder.processIdentifier, SIGKILL)
            holder.waitUntilExit()
            try WriterLock(url: url, patience: 2).holding {}
        }
    }
}
