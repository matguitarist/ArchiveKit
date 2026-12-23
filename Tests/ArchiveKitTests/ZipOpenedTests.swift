import CryptoKit
import Foundation
import ProcessKit
import Testing
@testable import ArchiveKit

@Suite struct ZipOpenedTests {
    /// A romset of 300 files: opening once and hashing each entry gives what hashing by name gives.
    @Test func hashesEveryEntryOfAnOpenedZipLikeByName() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        for index in 0..<300 { maker.file("set/rom\(index).bin", "rom \(index)") }
        maker.folder("set/")
        let zip = root.appending(path: "set.zip")
        try maker.write(to: zip)

        let opened = try Zip.open(zip)
        #expect(opened.url == zip)
        #expect(opened.entries == (try Zip.entries(zip)))
        let files = opened.entries.filter { !$0.isDirectory }
        #expect(files.count == 300)
        for entry in files {
            let byEntry = try opened.hashSync(entry, using: SHA256.self)
            #expect(byEntry == (try Zip.hashSync(entry.name, from: zip, using: SHA256.self)))
        }
        let first = try #require(opened.entry(named: "set/rom0.bin"))
        #expect(try opened.readSync(first, limit: 100) == Data("rom 0".utf8))
        #expect(try await opened.read(first, limit: 100) == Data("rom 0".utf8))
        #expect(try await opened.hash(first, using: Insecure.MD5.self) == md5(Data("rom 0".utf8)))
        #expect(throws: ArchiveError.tooLarge) { try opened.readSync(first, limit: 2) }
        var streamed = Data()
        try opened.stream(first) { streamed.append($0) }
        #expect(streamed == Data("rom 0".utf8))
        let target = root.appending(path: "out/rom0.bin")
        try opened.extractSync(first, to: target)
        #expect(readText(target) == "rom 0")
        try await opened.extract(try #require(opened.entry(named: "set/rom1.bin")), to: target)
        #expect(readText(target) == "rom 1")
        #expect(contents(root.appending(path: "out")) == ["rom0.bin"])
        // Folders and names that aren't there have no entry.
        #expect(opened.entry(named: "set/") == nil)
        #expect(opened.entry(named: "set/nope") == nil)
    }

    /// Two entries with one name: by name and by `entry(named:)`, the first one, as before.
    @Test func aRepeatedNameReadsTheFirst() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("a.txt", "first")
        maker.file("a.txt", "second")
        let zip = root.appending(path: "twice.zip")
        try maker.write(to: zip)
        let opened = try Zip.open(zip)
        #expect(try opened.readSync(try #require(opened.entry(named: "a.txt")), limit: 10) == Data("first".utf8))
        #expect(try Zip.readSync("a.txt", from: zip, limit: 10) == Data("first".utf8))
        #expect(try opened.readSync(opened.entries[1], limit: 10) == Data("second".utf8))
    }

    /// The zip changed on disk after `open`: other bytes are never returned as the entry's.
    @Test func aZipChangedAfterOpeningFailsRatherThanLying() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appending(path: "save.zip")
        var before = ZipMaker()
        before.file("save.dat", "aaaa")
        try before.write(to: zip)
        let opened = try Zip.open(zip)
        var after = ZipMaker()
        after.file("save.dat", "bbbb")
        try after.write(to: zip)
        #expect(throws: ArchiveError.self) { try opened.readSync(opened.entries[0], limit: 10) }
        try FileManager.default.removeItem(at: zip)
        #expect(throws: (any Error).self) { try opened.readSync(opened.entries[0], limit: 10) }
    }

    @Test func openingWhatIsntAZipSaysSo() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: ArchiveError.unreadable(root.appending(path: "none.zip"))) { try Zip.open(root.appending(path: "none.zip")) }
        try writeText("hello", to: root.appending(path: "t.zip"))
        #expect(throws: ArchiveError.notAZip(size: 5)) { try Zip.open(root.appending(path: "t.zip")) }
    }

    @Test func negativeLimitThrowsTooLargeWithoutCrashing() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("a.txt", "hello")
        maker.file("empty.txt", "")
        let zip = root.appending(path: "lim.zip")
        try maker.write(to: zip)
        let opened = try Zip.open(zip)
        for entry in opened.entries {
            #expect(throws: ArchiveError.tooLarge) { try opened.readSync(entry, limit: -1) }
            await #expect(throws: ArchiveError.tooLarge) { try await opened.read(entry, limit: Int.min) }
        }
        #expect(throws: ArchiveError.tooLarge) { try Zip.readSync("a.txt", from: zip, limit: -5) }
    }
}
