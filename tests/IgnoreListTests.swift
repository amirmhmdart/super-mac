import Foundation

// Tests for the Ignore List: the rules that keep Super Mac's hands off the user's files.
// Run with ./tools/test.sh (compiles Sources/ with -D TESTING plus this file).

@main
enum IgnoreListTests {
    static var failures = 0
    static var passed = 0

    static func check(_ ok: Bool, _ name: String, line: Int = #line) {
        if ok { passed += 1 } else { failures += 1; print("✗ \(name)  (IgnoreListTests.swift:\(line))") }
    }

    static func makeFile(_ url: URL, bytes: Int = 4096) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data(repeating: 7, count: bytes))
    }

    static func setIgnored(_ paths: [URL]) {
        UserDefaults.standard.set(paths.map { $0.standardizedFileURL.path }, forKey: "excluded")
    }

    @MainActor static func main() {
        let saved = UserDefaults.standard.stringArray(forKey: "excluded")
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: "excluded") } else { UserDefaults.standard.removeObject(forKey: "excluded") }
        }
        // Real path (/private/var/…), so it matches what directory listings return.
        let root = FileManager.default.temporaryDirectory.appending(path: "supermac-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }

        matching(root)
        removable(root)
        symlinks(root)
        clutterWalk(root)
        junkRemove()
        junkRemoveRefusesOutsideJunkFolders(root)
        autopilotKinds()

        print("\(passed) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    /// An ignored folder covers what's inside it, but not a neighbour whose name merely starts the same way.
    static func matching(_ root: URL) {
        let photos = root.appending(path: "Photos")
        setIgnored([photos])
        check(PrefKeys.isExcluded(photos), "the ignored folder itself is ignored")
        check(PrefKeys.isExcluded(photos.appending(path: "2024/beach.jpg")), "files inside an ignored folder are ignored")
        check(!PrefKeys.isExcluded(root.appending(path: "Photos Backup")), "a sibling with a longer name is not ignored")
        check(!PrefKeys.isExcluded(root), "the parent of an ignored folder is not itself ignored")
        check(PrefKeys.holdsExcluded(root), "the parent knows it holds something ignored")
        check(PrefKeys.mustKeep(root), "a folder holding something ignored must not be removed whole")
        check(AppScanner.ignored(root), "the uninstaller sees the parent as ignored")
        check(!AppScanner.ignored(root.appending(path: "Other")), "unrelated folders are not ignored")

        UserDefaults.standard.set([photos.path + "/"], forKey: "excluded")
        check(PrefKeys.isExcluded(photos.appending(path: "a.jpg")), "an entry saved with a trailing slash still works")
        check(!PrefKeys.isExcluded(root.appending(path: "Photos2")), "a trailing slash entry doesn't match a longer name")

        setIgnored([])
        check(!PrefKeys.isExcluded(photos), "an empty list ignores nothing")
        check(PrefKeys.removable(photos) == [photos], "with nothing ignored a folder is removable whole")
    }

    /// Cleaning around ignored items: everything else in the folder goes, the ignored item and its parents stay.
    static func removable(_ root: URL) {
        let cache = root.appending(path: "Cache")
        let keep = cache.appending(path: "game/saves")
        makeFile(keep.appending(path: "slot1.dat"))
        makeFile(cache.appending(path: "game/shaders.bin"))
        makeFile(cache.appending(path: "browser/blob"))
        setIgnored([keep])

        let parts = Set(PrefKeys.removable(cache).map { $0.standardizedFileURL.path })
        check(!parts.contains(cache.path), "the folder holding an ignored item is not removed whole")
        check(!parts.contains(cache.appending(path: "game").path), "the ignored item's parent is not removed whole")
        check(!parts.contains { $0.hasPrefix(keep.path) }, "nothing ignored is offered for removal")
        check(parts.contains(cache.appending(path: "game/shaders.bin").path), "files next to the ignored item are removable")
        check(parts.contains(cache.appending(path: "browser").path), "unrelated folders are removable whole")
        check(PrefKeys.removable(keep).isEmpty, "an ignored item is never removable")
    }

    /// A symlink that leads to an ignored item is left alone rather than followed.
    static func symlinks(_ root: URL) {
        let real = root.appending(path: "Real")
        makeFile(real.appending(path: "keep/a.txt"))
        let link = root.appending(path: "Link")
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        setIgnored([link.appending(path: "keep")])
        check(PrefKeys.removable(link).isEmpty, "a symlink holding an ignored item is not touched")
    }

    /// My Clutter's file walk never reports anything inside an ignored folder.
    static func clutterWalk(_ root: URL) {
        let docs = root.appending(path: "Docs")
        makeFile(docs.appending(path: "private/big.mov"), bytes: 2 << 20)
        makeFile(docs.appending(path: "public/big.mov"), bytes: 2 << 20)
        setIgnored([docs.appending(path: "private")])
        var seen: [String] = []
        ClutterScanner.walk([docs], minSize: 1 << 20) { u, _, _ in seen.append(u.standardizedFileURL.path) }
        check(seen.contains(docs.appending(path: "public/big.mov").path), "the walk finds files outside the ignored folder")
        check(!seen.contains { $0.contains("/private/") }, "the walk skips the ignored folder")

        setIgnored([docs])
        seen = []
        ClutterScanner.walk([docs], minSize: 1 << 20) { u, _, _ in seen.append(u.path) }
        check(seen.isEmpty, "an ignored root is not walked at all")
    }

    /// The real junk delete, in a throwaway folder inside ~/Library/Caches: it steps around ignored items.
    static func junkRemove() {
        let dir = home("Library/Caches/supermac-test-\(UUID().uuidString)").standardizedFileURL
        defer { try? FileManager.default.removeItem(at: dir) }
        let keep = dir.appending(path: "keep.db"), drop = dir.appending(path: "drop.db")
        makeFile(keep); makeFile(drop)

        setIgnored([keep])
        _ = JunkScanner.remove(FileItem(url: dir, size: FS.size(of: dir)))
        check(FS.exists(keep), "cleanup keeps an ignored file inside a cache folder")
        check(!FS.exists(drop), "cleanup removes the rest of that cache folder")

        setIgnored([dir])
        makeFile(drop)
        let left = JunkScanner.remove(FileItem(url: dir, size: FS.size(of: dir)))
        check(FS.exists(drop) && left > 0, "cleanup leaves an ignored cache folder completely alone")
        setIgnored([])
    }

    /// Junk removal refuses anything that isn't directly inside a known junk folder, whatever it's asked.
    static func junkRemoveRefusesOutsideJunkFolders(_ root: URL) {
        let precious = root.appending(path: "Thesis/final.docx")
        makeFile(precious)
        setIgnored([])
        let left = JunkScanner.remove(FileItem(url: precious, size: 4096))
        check(FS.exists(precious) && left == 4096, "a file outside the junk folders is never deleted")
        let folder = root.appending(path: "Thesis")
        _ = JunkScanner.remove(FileItem(url: folder, size: 4096))
        check(FS.exists(folder), "a folder outside the junk folders is never deleted")
        _ = JunkScanner.remove(FileItem(url: home("Documents"), size: 1))
        check(!JunkKind.allCases.flatMap(\.allowedParents).contains(homePath), "~/Documents' parent is not a junk folder")
    }

    /// Autopilot only ever cleans what apps rebuild themselves.
    @MainActor static func autopilotKinds() {
        let auto = Set(Automation.autoKinds)
        check(auto == [.caches, .logs, .temp, .savedState], "Autopilot cleans only caches, logs, temp files and saved states")
        check(!auto.contains(.trash), "Autopilot never empties the Trash")
        let parents = JunkKind.allCases.flatMap(\.allowedParents)
        check(!parents.contains(homePath), "the home folder itself is never a junk folder")
        check(!parents.contains(home("Documents").path) && !parents.contains(home("Desktop").path), "Documents and Desktop are never junk folders")
    }
}
