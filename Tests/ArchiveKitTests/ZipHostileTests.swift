import Foundation
import Testing
@testable import ArchiveKit

/// Zips made to crash a reader: ZIP64 numbers near 2^64 that wrap around when added, sizes that overflow
/// when summed. Each must throw `.damaged`, never stop the app.
@Suite struct ZipHostileTests {
    func expectDamaged(_ maker: ZipMaker, zip64: Bool = true, recordOffset: UInt64? = nil, directoryOffset: UInt64? = nil,
                       directorySize: UInt64? = nil) throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let zip = root.appending(path: "hostile.zip")
        try maker.write(to: zip, zip64: zip64, recordOffset: recordOffset, directoryOffset: directoryOffset, directorySize: directorySize)
        #expect(throws: ArchiveError.self) { try Zip.entries(zip) }
        do { _ = try Zip.entries(zip) } catch {
            guard case .damaged = error else { Issue.record("\(error)"); return }
        }
        #expect(throws: ArchiveError.self) { try Zip.unpackSync(zip, into: root.appending(path: "out")) }
        #expect(contents(root) == ["hostile.zip"])
    }

    @Test func aZip64RecordOffsetNear2To64IsDamaged() throws {
        var maker = ZipMaker()
        maker.file("a.txt", "hello")
        try expectDamaged(maker, recordOffset: .max)
        try expectDamaged(maker, recordOffset: .max - 40)
    }

    @Test func aZip64DirectoryThatWrapsAroundIsDamaged() throws {
        var maker = ZipMaker()
        maker.file("a.txt", "hello")
        try expectDamaged(maker, directoryOffset: .max - 4, directorySize: 100)
        try expectDamaged(maker, directoryOffset: 0, directorySize: .max)
    }

    @Test func aLinkWhoseLocalHeaderIsNear2To64IsDamaged() throws {
        var maker = ZipMaker()
        maker.items.append(.init(name: "up", data: Data("a".utf8), mode: 0o120777, zip64Offset: .max - 10))
        try expectDamaged(maker)
    }

    @Test func aFileWhoseLocalHeaderIsPastTheEndIsDamaged() throws {
        var maker = ZipMaker()
        maker.items.append(.init(name: "a.txt", data: Data("a".utf8), zip64Offset: .max - 10))
        try expectDamaged(maker)
        var far = ZipMaker()
        far.items.append(.init(name: "a.txt", data: Data("a".utf8), zip64Offset: 1 << 40))
        try expectDamaged(far)
    }

    @Test func sizesThatOverflowWhenSummedAreDamaged() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.items.append(.init(name: "a", data: Data("a".utf8), zip64Size: .max / 2 + 1))
        maker.items.append(.init(name: "b", data: Data("b".utf8), zip64Size: .max / 2 + 1))
        let zip = root.appending(path: "huge.zip")
        try maker.write(to: zip)
        #expect(try Zip.entries(zip).count == 2)
        #expect(throws: ArchiveError.damaged("sizes past 2^64")) { try Zip.uncompressedSize(zip) }
        #expect(throws: ArchiveError.damaged("sizes past 2^64")) {
            try Zip.unpackSync(zip, into: root.appending(path: "out"), maxBytes: 1 << 30)
        }
        #expect(contents(root) == ["huge.zip"])
    }
}
