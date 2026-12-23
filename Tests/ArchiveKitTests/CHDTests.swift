import Foundation
import ProcessKit
import Testing
@testable import ArchiveKit

/// A CHD v5 header with metadata entries tagged `tags`, as chdman lays them out.
func fakeCHDData(tags: [String], logicalBytes: UInt64 = 700_000_000, codecs: String = "cdlzcdzlcdfl") -> Data {
    var data = Data("MComprHD".utf8)
    func append(_ value: UInt64, _ count: Int) {
        for shift in stride(from: (count - 1) * 8, through: 0, by: -8) { data.append(UInt8((value >> UInt64(shift)) & 0xFF)) }
    }
    append(124, 4); append(5, 4)
    var codecBytes = Array(codecs.utf8)
    codecBytes += [UInt8](repeating: 0, count: max(0, 16 - codecBytes.count))
    data.append(contentsOf: codecBytes.prefix(16))
    append(logicalBytes, 8); append(0, 8)
    append(tags.isEmpty ? 0 : 124, 8)
    append(19_584, 4); append(2448, 4)
    data.append(contentsOf: [UInt8](repeating: 0xCD, count: 20) + [UInt8](repeating: 0xAB, count: 20) + [UInt8](repeating: 0, count: 20))
    for (index, tag) in tags.enumerated() {
        let text = Data("TRACK:\(index + 1) TYPE:MODE2_RAW\0".utf8)
        data.append(contentsOf: Array(tag.utf8))
        append(UInt64(text.count), 4)
        append(index == tags.count - 1 ? 0 : UInt64(data.count + 8 + text.count), 8)
        data.append(text)
    }
    return data
}

@Suite struct CHDHeaderTests {
    func write(_ data: Data, in root: URL, _ name: String = "disc.chd") throws -> URL {
        let url = root.appending(path: name)
        try data.write(to: url)
        return url
    }

    @Test func readsTheHeader() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let cd = try #require(CHD.header(try write(fakeCHDData(tags: ["CHT2", "CHT2", "CHT2"]), in: root)))
        #expect(cd.kind == .cd && cd.tracks == 3 && cd.logicalBytes == 700_000_000)
        #expect(cd.codecs == ["cdlz", "cdzl", "cdfl"])
        #expect(cd.sha1 == String(repeating: "ab", count: 20))
        #expect(cd.dataSHA1 == String(repeating: "cd", count: 20))
        #expect(cd.hunkBytes == 19_584 && cd.unitBytes == 2448 && !cd.hasParent)
        #expect(CHD.header(try write(fakeCHDData(tags: ["CHGD", "CHGD"]), in: root))?.kind == .gdrom)
        #expect(CHD.header(try write(fakeCHDData(tags: ["CHGD", "CHGD"]), in: root))?.tracks == 2)
        let dvd = CHD.header(try write(fakeCHDData(tags: ["DVD "]), in: root))
        #expect(dvd?.kind == .dvd && dvd?.tracks == nil)
        #expect(CHD.header(try write(fakeCHDData(tags: ["GDDD"]), in: root))?.kind == .hardDisk)
        #expect(CHD.header(try write(fakeCHDData(tags: []), in: root))?.kind == .other)
        #expect(CHD.header(try write(Data("not a chd at all, not at all, no".utf8), in: root)) == nil)
        #expect(CHD.header(try write(Data(), in: root)) == nil)
        #expect(CHD.header(root.appending(path: "missing.chd")) == nil)
        #expect(CHD.header(root) == nil)
    }

    @Test func hostileHeadersReadNothingFarAndNeverCrash() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let good = fakeCHDData(tags: ["CHT2", "CHT2"])
        func patched(_ offset: Int, _ value: UInt64, _ count: Int = 8, _ base: Data = good) -> Data {
            var data = base
            for index in 0..<count { data[offset + index] = UInt8((value >> UInt64((count - 1 - index) * 8)) & 0xFF) }
            return data
        }
        // Metadata offsets near 2^64, inside the header, past the end: refused with nil.
        for offset: UInt64 in [.max, .max - 8, 3, 123, UInt64(good.count), UInt64(good.count) - 4, 1 << 40] {
            let header = CHD.header(try write(patched(48, offset), in: root))
            #expect(header == nil, "\(offset)")
        }
        // An entry pointing at itself, or back at an earlier entry: refused with nil.
        var looping = patched(124 + 8, 124)
        #expect(CHD.header(try write(looping, in: root)) == nil)
        looping = patched(124 + 8, 124 + 4)
        #expect(CHD.header(try write(looping, in: root)) == nil)
        // A 2-entry metadata cycle: entry 0 -> entry 1 -> entry 0 must return nil.
        var cycle = good
        let entry1Offset = UInt64(124 + 16 + "TRACK:1 TYPE:MODE2_RAW\0".utf8.count)
        cycle = patched(124 + 8, entry1Offset, 8, cycle)
        cycle = patched(Int(entry1Offset) + 8, 124, 8, cycle)
        #expect(CHD.header(try write(cycle, in: root)) == nil)
        // A chain of 5000 entries: the walk stops at 1000.
        let long = fakeCHDData(tags: Array(repeating: "CHT2", count: 5000))
        #expect(CHD.header(try write(long, in: root))?.tracks == 1000)
        // A header length other than 124, another version, a zero hunk, codecs that aren't text, cut short.
        #expect(CHD.header(try write(patched(8, 200, 4), in: root)) == nil)
        #expect(CHD.header(try write(patched(12, 4, 4), in: root)) == nil)
        #expect(CHD.header(try write(patched(56, 0, 4), in: root)) == nil)
        #expect(CHD.header(try write(patched(16, 0xFF00_FF00, 4), in: root)) == nil)
        #expect(CHD.header(try write(good.prefix(123), in: root)) == nil)
        // Random bytes after a good start, many times.
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<500 {
            var data = good
            for _ in 0..<8 { data[Int.random(in: 8..<data.count, using: &generator)] = UInt8.random(in: 0...255, using: &generator) }
            _ = CHD.header(try write(data, in: root))
        }
    }
}

@Suite struct CHDToolTests {
    /// Stands in for chdman: "create* -i in -o out" writes out, "verify -i x" passes, "extract* -i chd -o out
    /// [-ob bin]" writes into the folder it runs in; an input or output whose name says "bad" fails (after
    /// writing half), "unverifiable" fails verify, "slow" sleeps 30 s, then writes "slept" to calls.
    func fakeCHDMan(in root: URL) throws -> URL {
        let script = root.appending(path: "bin/chdman")
        try writeText("""
        #!/bin/sh
        echo "$@" >> "$(dirname "$0")/calls"
        case "$3$5" in *slow*) sleep 30; echo slept >> "$(dirname "$0")/calls";; esac
        case "$1" in
          create*) case "$3$5" in *bad*) echo half > "$5"; echo "Error: bad input" >&2; exit 1;; esac
            printf 'Compressing, 25.0%% complete...\rCompressing, 75.0%% complete...\r' >&2
            echo chd > "$5";;
          verify) case "$3" in *unverifiable*) echo "Error: hunk 3 is wrong" >&2; exit 1;; esac
            printf 'Verifying, 50.0%% complete...\r' >&2
            exit 0;;
          extractcd) case "$3" in *bad*) echo half > "$5"; exit 1;; esac
            printf 'Extracting, 40.0%% complete...\rExtracting, 90.0%% complete...\r' >&2
            case "$5" in
              *.gdi) printf '2\n1 0 4 2352 track01.bin 0\n2 600 0 2352 track02.raw 0\n' > "$5"; echo a > track01.bin; echo b > track02.raw;;
              *) printf 'FILE "%s" BINARY\n' "$7" > "$5"; echo data > "$7";;
            esac;;
          extractdvd) printf 'Extracting, 50.0%% complete...\r' >&2; echo iso > "$5";;
          extracthd) printf 'Extracting, 50.0%% complete...\r' >&2; echo img > "$5";;
        esac
        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    func calls(_ root: URL) -> String { readText(root.appending(path: "bin/calls")) ?? "" }

    /// Waits until the fake chdman runs its slow create, so a stop lands while it sleeps, however busy the
    /// machine is.
    func waitForSlowStart(_ root: URL) async throws {
        let clock = ContinuousClock(), start = clock.now
        while !calls(root).contains("slow"), clock.now - start < .seconds(25) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(calls(root).contains("slow"), "the fake chdman never started")
    }

    @Test func findsCHDManInThePATHFirst() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = try fakeCHDMan(in: root)
        #expect(CHD.findCHDMan(path: fake.deletingLastPathComponent().path) == fake)
    }

    @Test func createsVerifiesThenPutsInPlace() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let chdman = try fakeCHDMan(in: root)
        let cue = root.appending(path: "games/Game (USA).cue")
        try writeText("FILE \"Game (USA).bin\" BINARY\n", to: cue)
        let chd = root.appending(path: "games/Game (USA).chd")
        #expect(try await CHD.create(from: cue, to: chd, chdman: chdman) == chd)
        #expect(readText(chd) == "chd\n")
        #expect(readText(cue) != nil, "the source stays")
        #expect(calls(root).contains("createcd -i \(cue.path)"))
        #expect(calls(root).contains("verify -i"))
        #expect(contents(root.appending(path: "games")) == ["Game (USA).chd", "Game (USA).cue"])

        // Again: there already, unless replacing.
        await #expect(throws: ArchiveError.exists(chd)) { try await CHD.create(from: cue, to: chd, chdman: chdman) }
        try await CHD.create(from: cue, to: chd, chdman: chdman, replacing: true)

        let iso = root.appending(path: "psp/Patapon.iso")
        try writeText("iso", to: iso)
        try CHD.createSync(from: iso, to: root.appending(path: "psp/Patapon.chd"), hunkBytes: 2048, chdman: chdman)
        #expect(calls(root).contains("createdvd -i \(iso.path)") && calls(root).contains("-hs 2048"))
        try CHD.createSync(from: iso, to: root.appending(path: "psp/AsCD.chd"), kind: .cd, chdman: chdman)
        #expect(calls(root).contains("createcd -i \(iso.path)"))
        let disk = root.appending(path: "hd/disk.img")
        try writeText("img", to: disk)
        try CHD.createSync(from: disk, to: root.appending(path: "hd/disk.chd"), chdman: chdman)
        #expect(calls(root).contains("createhd -i \(disk.path)"))
        #expect(CHD.kind(forSource: URL(fileURLWithPath: "/x/a.GDI")) == .gdrom)
    }

    @Test func aFailedOrUnverifiedCreateLeavesNothing() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let chdman = try fakeCHDMan(in: root)
        let bad = root.appending(path: "games/bad.cue")
        try writeText("FILE \"bad.bin\" BINARY\n", to: bad)
        await #expect(throws: ArchiveError.self) { try await CHD.create(from: bad, to: root.appending(path: "games/bad.chd"), chdman: chdman) }
        do { try await CHD.create(from: bad, to: root.appending(path: "games/bad.chd"), chdman: chdman) } catch let error as ArchiveError {
            #expect(error == .toolFailed("Error: bad input"))
        }
        let good = root.appending(path: "games/good.cue")
        try writeText("FILE \"good.bin\" BINARY\n", to: good)
        await #expect(throws: ArchiveError.toolFailed("Error: hunk 3 is wrong")) {
            try await CHD.create(from: good, to: root.appending(path: "games/unverifiable.chd"), chdman: chdman)
        }
        #expect(contents(root.appending(path: "games")) == ["bad.cue", "good.cue"])
        await #expect(throws: ArchiveError.unreadable(root.appending(path: "games/none.cue"))) {
            try await CHD.create(from: root.appending(path: "games/none.cue"), to: root.appending(path: "games/none.chd"), chdman: chdman)
        }
        await #expect(throws: ArchiveError.missingTool("chdman")) {
            try await CHD.create(from: good, to: root.appending(path: "games/good.chd"), chdman: root.appending(path: "bin/nothing"))
        }
        #expect(ArchiveError.missingTool("chdman").message(language: "en").contains("brew install rom-tools"))
        #expect(ArchiveError.missingTool("chdman").message(language: "fr").contains("brew install rom-tools"))
    }

    @Test func verifiesAndSaysWhatIsWrong() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let chdman = try fakeCHDMan(in: root)
        let fine = root.appending(path: "fine.chd")
        try fakeCHDData(tags: ["CHT2"]).write(to: fine)
        try await CHD.verify(fine, chdman: chdman)
        let broken = root.appending(path: "unverifiable.chd")
        try fakeCHDData(tags: ["CHT2"]).write(to: broken)
        #expect(throws: ArchiveError.toolFailed("Error: hunk 3 is wrong")) { try CHD.verifySync(broken, chdman: chdman) }
    }

    @Test func extractsEachKindBesideIt() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let chdman = try fakeCHDMan(in: root)
        let folder = root.appending(path: "psx")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let cd = folder.appending(path: "Game (USA).chd")
        try fakeCHDData(tags: ["CHT2"]).write(to: cd)
        let files = try await CHD.extract(cd, chdman: chdman)
        #expect(files.map(\.lastPathComponent) == ["Game (USA).cue", "Game (USA).bin"])
        #expect(readText(folder.appending(path: "Game (USA).cue")) == "FILE \"Game (USA).bin\" BINARY\n")
        #expect(contents(folder) == ["Game (USA).bin", "Game (USA).chd", "Game (USA).cue"], "the CHD stays, nothing hidden is left")
        await #expect(throws: ArchiveError.exists(folder.appending(path: "Game (USA).cue"))) { try await CHD.extract(cd, chdman: chdman) }
        try await CHD.extract(cd, chdman: chdman, replacing: true)

        let gd = root.appending(path: "dc/Crazy Taxi.chd")
        try FileManager.default.createDirectory(at: gd.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fakeCHDData(tags: ["CHGD", "CHGD"]).write(to: gd)
        #expect(try CHD.extractSync(gd, chdman: chdman).map(\.lastPathComponent) == ["Crazy Taxi.gdi", "track01.bin", "track02.raw"])

        let dvd = root.appending(path: "ps2/Game.chd")
        try FileManager.default.createDirectory(at: dvd.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fakeCHDData(tags: ["DVD "]).write(to: dvd)
        let elsewhere = root.appending(path: "out/Other name.iso")
        #expect(try CHD.extractSync(dvd, to: elsewhere, chdman: chdman) == [elsewhere])
        #expect(readText(elsewhere) == "iso\n")
        #expect(calls(root).contains("extractdvd -i \(dvd.path) -o Other name.iso"))

        let hd = root.appending(path: "hd/disk.chd")
        try FileManager.default.createDirectory(at: hd.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fakeCHDData(tags: ["GDDD"]).write(to: hd)
        #expect(try CHD.extractSync(hd, chdman: chdman).map(\.lastPathComponent) == ["disk.img"])
    }

    @Test func aFailedExtractLeavesOnlyTheCHD() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let chdman = try fakeCHDMan(in: root)
        let folder = root.appending(path: "psx")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bad = folder.appending(path: "bad.chd")
        try fakeCHDData(tags: ["CHT2"]).write(to: bad)
        await #expect(throws: ArchiveError.self) { try await CHD.extract(bad, chdman: chdman) }
        let other = folder.appending(path: "raw.chd")
        try fakeCHDData(tags: []).write(to: other)
        await #expect(throws: ArchiveError.notACHD) { try await CHD.extract(other, chdman: chdman) }
        let text = folder.appending(path: "text.chd")
        try writeText("not a chd", to: text)
        await #expect(throws: ArchiveError.notACHD) { try await CHD.extract(text, chdman: chdman) }
        #expect(contents(folder) == ["bad.chd", "raw.chd", "text.chd"])
    }

    @Test func aStopFlagEndsChdmanAndLeavesNothing() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let chdman = try fakeCHDMan(in: root)
        let iso = root.appending(path: "slow.iso")
        try writeText("iso", to: iso)
        let stop = Shell.CancelFlag()
        let work = Task { try await CHD.create(from: iso, to: root.appending(path: "slow.chd"), chdman: chdman, cancel: stop) }
        try await waitForSlowStart(root)
        // Timed from the stop, not from the start: on a busy CI runner the test itself can wait seconds for a
        // thread. The fake sleeps 30 s, so ending well before that means the stop ended it.
        let stopped = ContinuousClock.now
        stop.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(ContinuousClock.now - stopped < .seconds(10))
        #expect(!calls(root).contains("slept"), "chdman was stopped, not left to finish")
        #expect(contents(root).filter { !$0.hasPrefix("bin") } == ["slow.iso"])
    }

    /// Cancelling the task stops a running tool at once, even when the caller also gave a flag, and leaves
    /// that flag alone.
    @Test func cancellingTheTaskEndsChdmanAndLeavesTheFlagAlone() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let chdman = try fakeCHDMan(in: root)
        let iso = root.appending(path: "slow.iso")
        try writeText("iso", to: iso)
        let flag = Shell.CancelFlag()
        let task = Task { try await CHD.create(from: iso, to: root.appending(path: "slow.chd"), chdman: chdman, cancel: flag) }
        try await waitForSlowStart(root)
        let stopped = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - stopped < .seconds(10))
        #expect(!calls(root).contains("slept"), "chdman was stopped, not left to finish")
        #expect(!flag.isCancelled)
        #expect(contents(root).filter { !$0.hasPrefix("bin") } == ["slow.iso"])
    }

    /// The real chdman (`brew install rom-tools`): an ISO made here becomes a CHD, reads back as a DVD of the same
    /// size, verifies, and turns back into the same bytes.
    @Test(.enabled(if: CHD.findCHDMan() != nil, "chdman isn't installed"))
    func roundTripsAnISOWithTheRealChdman() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeText(String(repeating: "save data ", count: 5000), to: root.appending(path: "src/Disc/data.bin"))
        let iso = root.appending(path: "Game.iso")
        try await Shell.run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet", "-o", iso.path, root.appending(path: "src").path]).check()
        let chd = try await CHD.create(from: iso, to: root.appending(path: "Game.chd"), hunkBytes: 2048)
        let header = try #require(CHD.header(chd))
        let isoSize = try #require(try FileManager.default.attributesOfItem(atPath: iso.path)[.size] as? NSNumber).uint64Value
        #expect(header.kind == .dvd && header.logicalBytes == isoSize && header.hunkBytes == 2048 && header.sha1.count == 40)
        try await CHD.verify(chd)
        let back = try await CHD.extract(chd, to: root.appending(path: "back/Game.iso"))
        #expect(try Data(contentsOf: back[0]) == Data(contentsOf: iso))
        #expect(contents(root).allSatisfy { !$0.split(separator: "/").contains { $0.hasPrefix(".") } })
    }

    @Test func brokenSymlinksRefuseWhenReplacingIsFalseAndProgressReports() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let chdman = try fakeCHDMan(in: root)
        let cue = root.appending(path: "games/Game.cue")
        try writeText("FILE \"Game.bin\" BINARY\n", to: cue)

        // Broken symlink at CHD destination refuses create when replacing is false.
        let danglingCHD = root.appending(path: "games/Game.chd")
        try FileManager.default.createSymbolicLink(atPath: danglingCHD.path, withDestinationPath: root.appending(path: "missing").path)
        await #expect(throws: ArchiveError.exists(danglingCHD)) {
            try await CHD.create(from: cue, to: danglingCHD, chdman: chdman)
        }

        // Create with progress reporting.
        let realCHD = root.appending(path: "games/Real.chd")
        let createEvents = ProgressRecorder()
        try await CHD.create(from: cue, to: realCHD, chdman: chdman, progress: { done, total in
            createEvents.record(done, total)
        })
        let created = createEvents.snapshot()
        #expect(created.first == ProgressEvent(done: 0, total: 1000))
        #expect(created.contains(ProgressEvent(done: 225, total: 1000)))
        #expect(created.contains(ProgressEvent(done: 675, total: 1000)))
        #expect(created.contains(ProgressEvent(done: 950, total: 1000)))
        #expect(created.last == ProgressEvent(done: 1000, total: 1000))
        #expect(created.isMonotonic)

        // Verify with progress reporting.
        let verifyEvents = ProgressRecorder()
        try await CHD.verify(realCHD, chdman: chdman, progress: { done, total in
            verifyEvents.record(done, total)
        })
        #expect(verifyEvents.snapshot() == [
            ProgressEvent(done: 0, total: 1000),
            ProgressEvent(done: 500, total: 1000),
            ProgressEvent(done: 1000, total: 1000),
        ])

        // Broken symlink at secondary extracted target (.bin) refuses extract when replacing is false.
        let cd = root.appending(path: "extract/Disc.chd")
        try FileManager.default.createDirectory(at: cd.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fakeCHDData(tags: ["CHT2"]).write(to: cd)
        let danglingBin = root.appending(path: "extract/Disc.bin")
        try FileManager.default.createSymbolicLink(atPath: danglingBin.path, withDestinationPath: root.appending(path: "missing").path)
        await #expect(throws: ArchiveError.exists(danglingBin)) {
            try await CHD.extract(cd, chdman: chdman)
        }
        try FileManager.default.removeItem(at: danglingBin)

        // Extract with progress reporting.
        let extractEvents = ProgressRecorder()
        try await CHD.extract(cd, chdman: chdman, progress: { done, total in
            extractEvents.record(done, total)
        })
        #expect(extractEvents.snapshot() == [
            ProgressEvent(done: 0, total: 1000),
            ProgressEvent(done: 400, total: 1000),
            ProgressEvent(done: 900, total: 1000),
            ProgressEvent(done: 1000, total: 1000),
        ])
    }
}
