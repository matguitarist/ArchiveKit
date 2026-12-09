import Foundation
import ProcessKit
import Testing
@testable import ArchiveKit

@Suite struct ExtractTargetTests {
    /// A file's target that is a folder the person owns: refused, and the folder stays as it was.
    @Test func extractingOntoAFolderRefusesAndKeepsIt() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var maker = ZipMaker()
        maker.file("data.win", "data")
        let zip = root.appending(path: "g.zip")
        try maker.write(to: zip)
        try writeText("tar", to: root.appending(path: "src/data.win"))
        let tarball = root.appending(path: "g.tar.gz")
        try await Shell.run("/usr/bin/tar", ["-czf", tarball.path, "data.win"], in: root.appending(path: "src")).check()

        let folder = root.appending(path: "Saves")
        try writeText("precious", to: folder.appending(path: "slot1.sav"))
        let opened = try Zip.open(zip)
        let calls: [() throws -> Void] = [
            { try Zip.extractSync("data.win", from: zip, to: folder) },
            { try Zip.extractSync(["data.win": folder], from: zip) },
            { try opened.extractSync(opened.entries[0], to: folder) },
            { try AnyArchive.extractSync("data.win", from: tarball, to: folder) },
            { try AnyArchive.extractSync(["data.win": folder], from: tarball) },
        ]
        for call in calls {
            #expect(throws: ArchiveError.exists(folder)) { try call() }
            #expect(readText(folder.appending(path: "slot1.sav")) == "precious")
        }
        #expect(!contents(root).contains { $0.split(separator: "/").contains { $0.hasPrefix(".") } })
    }
}
