import Foundation
import ProcessKit
import Testing
@testable import ArchiveKit

/// Zips that declare fewer bytes than they hold: the limits count the bytes that come out, not the claims.
@Suite struct ActualBytesTests {
    /// 1 MB of zeros, deflated by Info-ZIP, whose local header and directory both say 1000 bytes.
    func understatedZip(in root: URL) throws -> URL {
        try FileManager.default.createDirectory(at: root.appending(path: "src"), withIntermediateDirectories: true)
        try Data(count: 1 << 20).write(to: root.appending(path: "src/zeros.bin"))
        let zip = root.appending(path: "bomb.zip")
        try Shell.runSync("/usr/bin/zip", ["-q", zip.path, "zeros.bin"], in: root.appending(path: "src")).check()
        try FileManager.default.removeItem(at: root.appending(path: "src"))
        var bytes = try Data(contentsOf: zip)
        let central = try #require(bytes.lastRange(of: Data([0x50, 0x4B, 0x01, 0x02])))
        var size = Data()
        size.le32(UInt32(1000))
        bytes.replaceSubrange((central.lowerBound + 24)..<(central.lowerBound + 28), with: size)
        bytes.replaceSubrange(22..<26, with: size)
        try bytes.write(to: zip)
        return zip
    }

    @Test func streamingStopsAtTheDeclaredSize() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = try understatedZip(in: root)
        var handed = 0
        #expect(throws: ArchiveError.damaged("zeros.bin is longer than its size")) {
            try Zip.stream("zeros.bin", from: zip) { handed += $0.count }
        }
        #expect(handed <= 1000)
    }

    /// ditto writes what the data holds, whatever the zip declares: with maxBytes, the bytes are counted first.
    @Test func maxBytesCountsTheBytesNotTheClaims() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = try understatedZip(in: root)
        #expect(try Zip.uncompressedSize(zip) == 1000)
        await #expect(throws: ArchiveError.damaged("zeros.bin is longer than its size")) {
            try await Zip.unpack(zip, into: root.appending(path: "out"), maxBytes: 2000)
        }
        #expect(contents(root) == ["bomb.zip"])
    }

    /// A tool's output written to a file stops at the limit, rather than filling the disk.
    @Test func aToolsOutputToAFileStopsAtItsLimit() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "out")
        let started = Date()
        #expect(throws: ArchiveError.tooLarge) {
            try Tool.run("/usr/bin/yes", [], to: file, limit: 1000, stop: Work.Stop())
        }
        #expect(Date().timeIntervalSince(started) < 5)
        let written = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
        #expect(written <= 1000)
        try Tool.run("/bin/echo", ["hello"], to: file, limit: 1000, stop: Work.Stop())
        #expect(readText(file) == "hello\n")
    }

    @Test func aWriteFailureInToolRunIsNeverSilentEvenWhenChildExitsZero() throws {
        // echo exits 0 quickly: write error must still surface rather than succeeding silently.
        #expect(throws: CocoaError.self) {
            try Tool.run("/bin/echo", ["hello"], limit: 1000, stop: Work.Stop()) { _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }

        // Racing stopTool against a continuous stream (yes) must stop the child promptly and throw the write error.
        let started = Date()
        #expect(throws: CocoaError.self) {
            try Tool.run("/usr/bin/yes", [], limit: 1 << 20, stop: Work.Stop()) { _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }
}
