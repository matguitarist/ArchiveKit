import Foundation
import Testing
@testable import ArchiveKit

@Suite struct ZipReadingTests {
    @Test func readsEntriesFromTheDirectory() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeText("print('hi')", to: root.appending(path: "src/Game/game/script.rpy"))
        try writeText(String(repeating: "x", count: 10_000), to: root.appending(path: "src/Game/big.txt"))
        let zip = root.appending(path: "game.zip")
        try await infoZip(["Game"], in: root.appending(path: "src"), to: zip)

        #expect(Zip.isZip(zip))
        let entries = try Zip.entries(zip)
        let names = entries.map(\.name)
        #expect(names.contains("Game/"))
        #expect(names.contains("Game/game/script.rpy"))
        let big = try #require(entries.first { $0.name == "Game/big.txt" })
        #expect(big.size == 10_000)
        #expect(big.compressedSize < 10_000)
        #expect(big.method == 8)
        #expect(entries.first { $0.name == "Game/" }?.isDirectory == true)
        #expect(try Zip.uncompressedSize(zip) == 10_011)
        #expect(Zip.topLevelNames(entries) == ["Game"])
        #expect(Zip.unsafeEntry(entries) == nil)
    }

    @Test func aFileThatIsntAZip() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let text = root.appending(path: "notes.zip")
        try writeText("not a zip at all", to: text)
        #expect(!Zip.isZip(text))
        #expect(throws: ArchiveError.notAZip(size: 16)) { try Zip.entries(text) }
        let empty = root.appending(path: "empty.zip")
        try Data().write(to: empty)
        #expect(throws: ArchiveError.notAZip(size: 0)) { try Zip.entries(empty) }
    }

    @Test func aMissingOrUnreadableFileSaysSoRatherThanEmpty() throws {
        let root = try temporaryFolder()
        defer {
            chmod(root.appending(path: "locked.zip").path, 0o644)
            try? FileManager.default.removeItem(at: root)
        }
        let missing = root.appending(path: "missing.zip")
        #expect(throws: ArchiveError.unreadable(missing)) { try Zip.entries(missing) }
        #expect(throws: ArchiveError.unreadable(root)) { try Zip.entries(root) }
        var maker = ZipMaker()
        maker.file("a.txt", "a")
        let locked = root.appending(path: "locked.zip")
        try maker.write(to: locked)
        chmod(locked.path, 0)
        #expect(throws: ArchiveError.unreadable(locked)) { try Zip.entries(locked) }
        #expect(ArchiveError.unreadable(missing).message(language: "en").contains("“missing.zip” can't be read"))
        #expect(ArchiveError.unreadable(missing).message(language: "fr").contains("ne peut pas être lu"))
    }

    @Test func namesWithoutTheUTF8FlagAreCP437UnlessTheyAreUTF8() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        // Windows' zip: "café.txt" and "Straße/Σ.txt" in code page 437, no UTF-8 flag.
        maker.items.append(.init(name: "", data: Data("a".utf8), rawName: Data([0x63, 0x61, 0x66, 0x82, 0x2E, 0x74, 0x78, 0x74]), utf8Flag: false))
        maker.items.append(.init(name: "", data: Data("b".utf8), rawName: Data("Stra".utf8) + Data([0xE1]) + Data("e/".utf8) + Data([0xE4]) + Data(".txt".utf8), utf8Flag: false))
        // ditto's zip: UTF-8 without the flag.
        maker.items.append(.init(name: "naïve.txt", data: Data("c".utf8), utf8Flag: false))
        let zip = root.appending(path: "dos.zip")
        try maker.write(to: zip)
        #expect(try Zip.names(zip) == ["café.txt", "Straße/Σ.txt", "naïve.txt"])
        #expect(try Zip.readSync("café.txt", from: zip, limit: 10) == Data("a".utf8))
    }

    @Test func theInfoZipUnicodePathFieldNamesTheEntry() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        func unicodePath(_ name: String, for raw: Data, crc: UInt32? = nil) -> Data {
            var field = Data()
            let utf8 = Data(name.utf8)
            field.le16(UInt16(0x7075)); field.le16(UInt16(5 + utf8.count)); field.append(1)
            field.le32(UInt32(crc ?? ZipMaker.crc32(raw))); field.append(utf8)
            return field
        }
        let raw = Data("__.txt".utf8)
        var maker = ZipMaker()
        maker.items.append(.init(name: "", data: Data("a".utf8), rawName: raw, utf8Flag: false, extra: unicodePath("日本.txt", for: raw)))
        // A stale field (the entry was renamed since): its CRC is not the name's, so the name stays.
        maker.items.append(.init(name: "", data: Data("b".utf8), rawName: Data("kept.txt".utf8), utf8Flag: false,
                                 extra: unicodePath("old.txt", for: raw, crc: 0x1234_5678)))
        let zip = root.appending(path: "u.zip")
        try maker.write(to: zip)
        #expect(try Zip.names(zip) == ["日本.txt", "kept.txt"])
        #expect(try Zip.readSync("日本.txt", from: zip, limit: 10) == Data("a".utf8))
    }

    @Test func crc32MatchesTheStandardCheckValue() {
        var crc = CRC32()
        crc.update(Data("123456789".utf8))
        #expect(crc.value == 0xCBF4_3926)
        var split = CRC32()
        split.update(Data("1234".utf8))
        split.update(Data())
        split.update(Data("56789".utf8))
        #expect(split.value == 0xCBF4_3926)
        let big = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        var whole = CRC32()
        whole.update(big)
        #expect(whole.value == ZipMaker.crc32(big))
    }

    @Test func aCutZipIsDamaged() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("a.txt", "hello")
        let zip = root.appending(path: "a.zip")
        try maker.write(to: zip)
        let whole = try Data(contentsOf: zip)
        try whole.prefix(whole.count - 30).write(to: zip)
        #expect(throws: ArchiveError.self) { try Zip.entries(zip) }
    }

    @Test func readsZIP64Records() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("one.txt", "1")
        maker.file("two/three.txt", "33")
        let zip = root.appending(path: "big.zip")
        try maker.write(to: zip, zip64: true)
        #expect(try Zip.names(zip) == ["one.txt", "two/three.txt"])
        #expect(try Zip.uncompressedSize(zip) == 3)
    }

    @Test func readsSymbolicLinksAndWhereTheyPoint() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("lib/real.dylib", "binary")
        maker.link("lib/current.dylib", to: "real.dylib")
        let zip = root.appending(path: "links.zip")
        try maker.write(to: zip)
        let link = try #require(try Zip.entries(zip).first { $0.isSymlink })
        #expect(link.name == "lib/current.dylib")
        #expect(link.linkTarget == "real.dylib")
        #expect(Zip.unsafeEntry(try Zip.entries(zip)) == nil)
    }

    @Test func macMetadataIsMarked() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("Saves/save1", "s")
        maker.file("__MACOSX/Saves/._save1", "fork")
        let zip = root.appending(path: "m.zip")
        try maker.write(to: zip)
        let entries = try Zip.entries(zip)
        #expect(entries.filter(\.isMacMetadata).map(\.name) == ["__MACOSX/Saves/._save1"])
        #expect(Zip.topLevelNames(entries) == ["Saves"])
    }
}

@Suite struct UnsafeNameTests {
    @Test func namesThatStayInside() {
        #expect(Zip.unsafeEntry(["Game/game/script.rpy", "Game/./lib/", "a b/c:d.txt", "dots..txt", "...", ".hidden"]) == nil)
    }

    @Test func namesThatEscape() {
        #expect(Zip.unsafeEntry(["Game/../../evil.sh"]) == "Game/../../evil.sh")
        #expect(Zip.unsafeEntry(["/etc/passwd"]) == "/etc/passwd")
        #expect(Zip.unsafeEntry(["a/b/../../../c"]) == "a/b/../../../c")
        #expect(Zip.unsafeEntry(["game/ok.rpy", "../../evil.rpy"]) == "../../evil.rpy")
        #expect(Zip.unsafeEntry(["..\\windows.dll"]) == "..\\windows.dll")
        #expect(Zip.unsafeEntry(["\\server\\share"]) == "\\server\\share")
        #expect(Zip.unsafeEntry(["C:/Windows/evil.exe"]) == "C:/Windows/evil.exe")
        #expect(Zip.unsafeEntry(["c:evil"]) == "c:evil")
        #expect(Zip.unsafeEntry([""]) == "")
        #expect(Zip.unsafeEntry(["a/../b"]) == "a/../b")
    }

    @Test func linksThatEscape() {
        func entry(_ name: String, link: String? = nil) -> Zip.Entry {
            Zip.Entry(name: name, size: 0, compressedSize: 0, method: 0, crc32: 0, isDirectory: false,
                      isSymlink: link != nil, linkTarget: link)
        }
        #expect(Zip.unsafeEntry([entry("a/l", link: "../b")]) == nil)
        #expect(Zip.unsafeEntry([entry("a/l", link: "../../b")]) == "a/l")
        #expect(Zip.unsafeEntry([entry("l", link: "/etc")]) == "l")
        #expect(Zip.unsafeEntry([entry("l", link: "")]) == "l")
        // A link to a folder inside, then a file written through it: refused all the same.
        #expect(Zip.unsafeEntry([entry("l", link: "sub"), entry("l/file")]) == "l/file")
    }
}
