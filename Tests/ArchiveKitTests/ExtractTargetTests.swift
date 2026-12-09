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

    /// A game's executable comes out executable, from a zip and from a tarball; setuid never does.
    @Test func extractedFilesKeepTheirExecutableBit() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeText("#!/bin/sh\n", to: root.appending(path: "src/Game/run.sh"))
        try writeText("data", to: root.appending(path: "src/Game/data.win"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appending(path: "src/Game/run.sh").path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: root.appending(path: "src/Game/data.win").path)
        let zip = root.appending(path: "g.zip")
        try await infoZip(["Game"], in: root.appending(path: "src"), to: zip)
        let tarball = root.appending(path: "g.tar.gz")
        try await Shell.run("/usr/bin/tar", ["-czf", tarball.path, "Game"], in: root.appending(path: "src")).check()
        func mode(_ url: URL) throws -> Int {
            try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        }

        #expect(try Zip.entries(zip).first { $0.name == "Game/run.sh" }?.permissions == 0o755)
        try Zip.extractSync("Game/run.sh", from: zip, to: root.appending(path: "a/run.sh"))
        try Zip.extractSync(["Game/run.sh": root.appending(path: "b/run.sh"), "Game/data.win": root.appending(path: "b/data.win")], from: zip)
        try AnyArchive.extractSync("Game/run.sh", from: tarball, to: root.appending(path: "c/run.sh"))
        for folder in ["a", "b", "c"] { #expect(try mode(root.appending(path: "\(folder)/run.sh")) & 0o111 == 0o111, "\(folder)") }
        #expect(try mode(root.appending(path: "b/data.win")) & 0o111 == 0)

        // A zip that asks for setuid and no access for its owner: executable, the owner can read and write, no setuid.
        var maker = ZipMaker()
        maker.items.append(ZipMaker.Item(name: "tool", data: Data("x".utf8), mode: 0o104_011))
        let odd = root.appending(path: "odd.zip")
        try maker.write(to: odd)
        try Zip.extractSync("tool", from: odd, to: root.appending(path: "d/tool"))
        #expect(try mode(root.appending(path: "d/tool")) == 0o611)
    }
}
