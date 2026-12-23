import CryptoKit
import Foundation
import ProcessKit
import Testing
@testable import ArchiveKit

@Suite struct AnyArchiveTests {
    @Test func listsReadsAndUnpacksATarball() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeText("pak", to: root.appending(path: "src/Mod/Mod [v2].pak"))
        try writeText("readme", to: root.appending(path: "src/Mod/readme.txt"))
        let archive = root.appending(path: "mod.tar.gz")
        try await Shell.run("/usr/bin/tar", ["-czf", archive.path, "Mod"], in: root.appending(path: "src")).check()

        let names = try await AnyArchive.names(archive)
        #expect(Set(names) == ["Mod/", "Mod/Mod [v2].pak", "Mod/readme.txt"])
        #expect(try await AnyArchive.read("Mod/Mod [v2].pak", from: archive, limit: 10) == Data("pak".utf8))
        await #expect(throws: ArchiveError.tooLarge) { try await AnyArchive.read("Mod/readme.txt", from: archive, limit: 2) }
        await #expect(throws: ArchiveError.missingEntry("x")) { try await AnyArchive.read("x", from: archive, limit: 2) }

        let file = root.appending(path: "one/readme.txt")
        try await AnyArchive.extract("Mod/readme.txt", from: archive, to: file)
        #expect(readText(file) == "readme")

        let out = try await AnyArchive.unpack(archive, into: root.appending(path: "out"))
        #expect(readText(out.appending(path: "Mod/Mod [v2].pak")) == "pak")
        #expect(!contents(root).contains { $0.hasPrefix(".") })
    }

    /// Every format macOS can make itself, made here, then listed, read, extracted and unpacked through bsdtar.
    @Test(arguments: ["tar.zst", "tar.lz4", "tar.lzma", "cpio", "xar", "iso"])
    func readsTheFormatsMacOSMakes(_ format: String) async throws {
        let root = try temporaryFolder()
        defer {
            _ = try? Shell.runSync("/bin/chmod", ["-R", "u+w", root.path])
            try? FileManager.default.removeItem(at: root)
        }
        let source = root.appending(path: "src")
        try writeText("pak", to: source.appending(path: "Mod/data [v2].pak"))
        try writeText("readme", to: source.appending(path: "Mod/docs/readme.txt"))
        let archive = root.appending(path: "mod.\(format)")
        #expect(AnyArchive.isArchive(archive))
        let make: (String, [String]) = switch format {
        case "tar.zst": ("/usr/bin/tar", ["--zstd", "-cf", archive.path, "Mod"])
        case "tar.lz4": ("/usr/bin/tar", ["--lz4", "-cf", archive.path, "Mod"])
        case "tar.lzma": ("/usr/bin/tar", ["--lzma", "-cf", archive.path, "Mod"])
        case "cpio": ("/usr/bin/tar", ["--format", "cpio", "-cf", archive.path, "Mod"])
        case "xar": ("/usr/bin/tar", ["--format", "xar", "-cf", archive.path, "Mod"])
        default: ("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-o", archive.path, source.path])
        }
        try await Shell.run(make.0, make.1, in: source).check()

        let names = try await AnyArchive.names(archive)
        let pak = try #require(names.first { $0.hasSuffix("Mod/data [v2].pak") }, "\(names)")
        let readme = try #require(names.first { $0.hasSuffix("Mod/docs/readme.txt") }, "\(names)")
        #expect(Zip.unsafeEntry(names) == nil)
        #expect(try await AnyArchive.read(pak, from: archive, limit: 10) == Data("pak".utf8))
        let file = root.appending(path: "one/readme.txt")
        try await AnyArchive.extract(readme, from: archive, to: file)
        #expect(readText(file) == "readme")
        let out = try await AnyArchive.unpack(archive, into: root.appending(path: "out"))
        #expect(readText(out.appending(path: "Mod/data [v2].pak")) == "pak")
        #expect(readText(out.appending(path: "Mod/docs/readme.txt")) == "readme")
    }

    @Test func readsAnAccentedNameHowEverItIsSpelled() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "src")
        try writeText("café", to: source.appending(path: "Mod/caf\u{E9}.txt"))
        let archive = root.appending(path: "mod.iso")
        try await Shell.run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-o", archive.path, source.path]).check()
        for spelling in ["Mod/caf\u{E9}.txt", "Mod/cafe\u{301}.txt"] {
            #expect(try await AnyArchive.read(spelling, from: archive, limit: 10) == Data("café".utf8))
        }
    }

    /// tar says which file it wrote on stderr; a limit smaller than that line (ProcessKit 0.3.0 bounds stderr by
    /// outputLimit too) must still read the entry, not answer .missingEntry.
    @Test func aLimitShorterThanTheNameStillReadsTheEntry() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "Mod/A rather long folder name/data [v2].pak"
        try writeText("pak", to: root.appending(path: "src/" + name))
        let archive = root.appending(path: "mod.tar.gz")
        try await Shell.run("/usr/bin/tar", ["-czf", archive.path, "Mod"], in: root.appending(path: "src")).check()
        #expect(try await AnyArchive.read(name, from: archive, limit: 3) == Data("pak".utf8))
        #expect(try AnyArchive.readSync("Mod/A rather long folder name/data [v2].pak", from: archive, limit: 4) == Data("pak".utf8))
        await #expect(throws: ArchiveError.tooLarge) { try await AnyArchive.read(name, from: archive, limit: 2) }
    }

    /// Reading one entry runs tar once (no listing first); these pin what it answers for every kind of name.
    @Test func oneEntryByAnyNameAnswersTheSameInOnePass() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeText("pak", to: root.appending(path: "src/Mod/Mod [v2].pak"))
        try writeText("café", to: root.appending(path: "src/Mod/caf\u{E9}.txt"))
        let archive = root.appending(path: "mod.tar.gz")
        try await Shell.run("/usr/bin/tar", ["-czf", archive.path, "Mod"], in: root.appending(path: "src")).check()

        for missing in ["Mod", "Mod/", "Mod/nope.txt", "Mod/*"] {
            await #expect(throws: ArchiveError.missingEntry(missing)) { try await AnyArchive.read(missing, from: archive, limit: 99) }
            #expect(throws: ArchiveError.missingEntry(missing)) { try AnyArchive.stream(missing, from: archive) { _ in } }
            #expect(throws: ArchiveError.missingEntry(missing)) { try AnyArchive.hashSync(missing, from: archive, using: Insecure.MD5.self) }
            #expect(throws: ArchiveError.missingEntry(missing)) {
                try AnyArchive.extractSync(missing, from: archive, to: root.appending(path: "one/x"))
            }
            #expect(throws: ArchiveError.missingEntry(missing)) {
                try AnyArchive.extractSync([missing: root.appending(path: "one/x")], from: archive)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "one/x").path))
        #expect(throws: ArchiveError.unsafeEntry("../x")) { try AnyArchive.extractSync(["../x": root.appending(path: "one/x")], from: archive) }

        // The decomposed spelling of an entry stored composed, by every call.
        let decomposed = "Mod/cafe\u{301}.txt"
        #expect(try AnyArchive.readSync(decomposed, from: archive, limit: 10) == Data("café".utf8))
        #expect(try AnyArchive.hashSync(decomposed, from: archive, using: Insecure.MD5.self) == md5(Data("café".utf8)))
        try AnyArchive.extractSync(decomposed, from: archive, to: root.appending(path: "one/cafe.txt"))
        #expect(readText(root.appending(path: "one/cafe.txt")) == "café")
        try AnyArchive.extractSync([decomposed: root.appending(path: "two/cafe.txt"), "Mod/Mod [v2].pak": root.appending(path: "two/p")], from: archive)
        #expect(readText(root.appending(path: "two/cafe.txt")) == "café" && readText(root.appending(path: "two/p")) == "pak")
        var streamed = Data()
        try AnyArchive.stream("Mod/Mod [v2].pak", from: archive) { streamed.append($0) }
        #expect(streamed == Data("pak".utf8))
        #expect(!contents(root).contains { $0.split(separator: "/").contains { $0.hasPrefix(".") } })
    }

    @Test func extensionsIncludeTheNewFormats() {
        for name in ["a.tar.zst", "a.TZST", "a.tar.lz4", "a.tar.lzma", "a.tlz", "a.cpio", "a.xar", "a.iso", "a.cab", "a.lha", "a.lzh", "a.7z", "a.rar"] {
            #expect(AnyArchive.isArchive(URL(fileURLWithPath: "/x/\(name)")), "\(name)")
        }
        #expect(!AnyArchive.isArchive(URL(fileURLWithPath: "/x/a.chd")))
    }

    @Test func refusesDotDotNames() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeText("evil", to: root.appending(path: "src/evil.txt"))
        let archive = root.appending(path: "evil.tar")
        // bsdtar's -s renames the entry as it's stored.
        try await Shell.run("/usr/bin/tar", ["-cf", archive.path, "-s", ",^,../../,", "evil.txt"], in: root.appending(path: "src")).check()
        #expect(try await AnyArchive.names(archive) == ["../../evil.txt"])
        let work = root.appending(path: "work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        await #expect(throws: ArchiveError.unsafeEntry("../../evil.txt")) {
            try await AnyArchive.unpack(archive, into: work.appending(path: "out"))
        }
        #expect(contents(work).isEmpty)
    }

    @Test func refusesALinkPointingOut() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "src")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: source.appending(path: "docs").path, withDestinationPath: "/tmp")
        let archive = root.appending(path: "link.tar")
        try await Shell.run("/usr/bin/tar", ["-cf", archive.path, "docs"], in: source).check()
        let work = root.appending(path: "work")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        await #expect(throws: ArchiveError.unsafeEntry("docs")) { try await AnyArchive.unpack(archive, into: work.appending(path: "out")) }
        #expect(contents(work).isEmpty)
    }

    @Test func aBrokenArchiveFails() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appending(path: "bad.7z")
        try writeText("not an archive", to: archive)
        await #expect(throws: ArchiveError.self) { try await AnyArchive.unpack(archive, into: root.appending(path: "out")) }
        #expect(contents(root) == ["bad.7z"])
    }

    @Test func namesPreserveCarriageReturnsWithoutSplitting() {
        let raw = Data("App/\nApp/Icon\r\nApp/a\rb\nApp/ok.txt\n".utf8)
        #expect(AnyArchive.parseNames(raw) == ["App/", "App/Icon\r", "App/a\rb", "App/ok.txt"])
    }

    @Test func brokenSymlinkAtTargetRefusesWhenReplacingIsFalse() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeText("pak", to: root.appending(path: "src/a.txt"))
        let archive = root.appending(path: "a.tar.gz")
        try await Shell.run("/usr/bin/tar", ["-czf", archive.path, "a.txt"], in: root.appending(path: "src")).check()
        let dangling = root.appending(path: "out")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: root.appending(path: "missing").path)
        await #expect(throws: ArchiveError.exists(dangling)) { try await AnyArchive.unpack(archive, into: dangling) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: dangling.path) == root.appending(path: "missing").path)
    }

    @Test func unpackReportsProgressAndDirectStreamStopsPromptlyOnError() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data((0..<(2 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try FileManager.default.createDirectory(at: root.appending(path: "src/Mod"), withIntermediateDirectories: true)
        try payload.write(to: root.appending(path: "src/Mod/big.bin"))
        try writeText("small", to: root.appending(path: "src/Mod/small.txt"))
        let archive = root.appending(path: "mod.tar")
        try await Shell.run("/usr/bin/tar", ["-cf", archive.path, "Mod"], in: root.appending(path: "src")).check()

        // Progress reporting on unpack.
        let events = ProgressRecorder()
        try await AnyArchive.unpack(archive, into: root.appending(path: "out"), progress: { done, total in
            events.record(done, total)
        })
        let recorded = events.snapshot()
        #expect(recorded.first == ProgressEvent(done: 0, total: 3))
        #expect(recorded.last == ProgressEvent(done: 3, total: 3))
        #expect(recorded.isMonotonic)

        // Direct stream delivers all bytes without staging to /tmp.
        var streamed = Data()
        try AnyArchive.stream("Mod/big.bin", from: archive) { streamed.append($0) }
        #expect(streamed == payload)

        // Throwing inside chunk stops tar promptly and propagates the caller's error.
        struct StopStream: Error {}
        var seenChunks = 0
        #expect(throws: StopStream.self) {
            try AnyArchive.stream("Mod/big.bin", from: archive) { _ in
                seenChunks += 1
                throw StopStream()
            }
        }
        #expect(seenChunks == 1)
        #expect(throws: ArchiveError.tooLarge) { try AnyArchive.readSync("Mod/small.txt", from: archive, limit: -1) }
    }
}

@Suite struct UniqueNameTests {
    @Test func numbersBeforeTheExtension() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(UniqueName.name(for: "Backup.zip", in: root) == "Backup.zip")
        try writeText("", to: root.appending(path: "Backup.zip"))
        #expect(UniqueName.name(for: "Backup.zip", in: root) == "Backup 2.zip")
        try writeText("", to: root.appending(path: "Backup 2.zip"))
        #expect(UniqueName.url(for: "Backup.zip", in: root).lastPathComponent == "Backup 3.zip")
        try FileManager.default.createDirectory(at: root.appending(path: "My.Project"), withIntermediateDirectories: true)
        #expect(UniqueName.name(for: "My.Project", in: root, isFolder: true) == "My.Project 2")
        // A broken symlink must count as taken.
        try FileManager.default.createSymbolicLink(atPath: root.appending(path: "Backup 3.zip").path, withDestinationPath: root.appending(path: "missing").path)
        #expect(UniqueName.name(for: "Backup.zip", in: root) == "Backup 4.zip")
    }

    @Test func splitsAndReadsNumbers() {
        #expect(UniqueName.split("Save.tar.gz") == ("Save.tar", "gz"))
        #expect(UniqueName.split(".hidden") == (".hidden", ""))
        #expect(UniqueName.split("folder.d", isFolder: true) == ("folder.d", ""))
        #expect(UniqueName.number(in: "Auto 3") == 3)
        #expect(UniqueName.number(in: "Auto") == 1)
        #expect(UniqueName.number(in: "Year 1") == 1)
    }
}
