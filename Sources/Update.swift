import SwiftUI
import AppKit

// MARK: - In-app updates (GitHub releases)
//
// Checks this repo's latest release, downloads its .dmg, checks the app inside is Super Mac and newer,
// swaps it in place of the running copy and relaunches. If anything goes wrong it falls back to
// opening the release page, so the user can always update by hand.

@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    enum State: Equatable {
        case idle, checking, upToDate
        case available(String)          // tag, e.g. "v0.9.2-beta"
        case downloading, installing
        case failed(String)
    }
    @Published var state: State = .idle
    @Published private(set) var notes = ""
    private var dmgURL: URL?

    private let lastCheckKey = "lastUpdateCheck"

    var isAvailable: Bool { if case .available = state { return true } else { return false } }

    /// Automatic check: at most once every 12 hours, and only when the user leaves it on in Settings.
    func checkIfDue() {
        guard Prefs.shared.autoUpdate, state == .idle || state == .upToDate else { return }
        if let last = UserDefaults.standard.object(forKey: lastCheckKey) as? Date, Date().timeIntervalSince(last) < 12 * 3600 { return }
        check(silent: true)
    }

    func check(silent: Bool = false) {
        if !silent { state = .checking }
        Task {
            UserDefaults.standard.set(Date(), forKey: lastCheckKey)
            guard let r = await Updater.latestRelease() else {
                if !silent { state = .failed("Couldn't reach GitHub") }
                return
            }
            if r.version.compare(AppInfo.version, options: .numeric) == .orderedDescending {
                let wasAvailable = isAvailable
                dmgURL = r.dmg; notes = r.notes
                state = .available(r.tag)
                if silent && !wasAvailable {
                    Notifier.post("Super Mac \(r.tag) is ready", "Open Super Mac › About to update in one click.")
                }
            } else if !silent {
                state = .upToDate
            }
        }
    }

    struct Release { let tag: String; let version: String; let dmg: URL?; let notes: String }

    nonisolated static func latestRelease() async -> Release? {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(AppInfo.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 20
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return nil }
        let version = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).components(separatedBy: "-")[0]
        let assets = json["assets"] as? [[String: Any]] ?? []
        let dmg = assets.lazy
            .compactMap { a -> URL? in
                guard let name = a["name"] as? String, name.lowercased().hasSuffix(".dmg"),
                      let u = a["browser_download_url"] as? String else { return nil }
                return URL(string: u)
            }.first
        return Release(tag: tag, version: version, dmg: dmg, notes: (json["body"] as? String) ?? "")
    }

    /// Download, verify, swap and relaunch.
    func install() {
        guard let dmg = dmgURL else { NSWorkspace.shared.open(AppInfo.releasesURL); return }
        let tag: String = { if case .available(let t) = state { return t } else { return "" } }()
        state = .downloading
        Task {
            do {
                let (file, resp) = try await URLSession.shared.download(from: dmg)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("The download failed") }
                state = .installing
                let staged = try await Task.detached(priority: .userInitiated) { try Updater.stage(dmg: file) }.value
                try await Updater.swap(staged: staged)
                Updater.relaunchWhenQuit()
                NSApp.terminate(nil)
            } catch {
                state = .failed((error as? UpdateError)?.message ?? "Update failed")
                dmgURL = dmg
                // Leave a way forward: the Get button opens the release page.
                if !tag.isEmpty { try? await Task.sleep(for: .seconds(3)); state = .available(tag); dmgURL = nil }
            }
        }
    }

    struct UpdateError: Error { let message: String; init(_ m: String) { message = m } }

    /// Mounts the disk image, copies the app out and checks it. Returns the staged copy.
    nonisolated static func stage(dmg: URL) throws -> URL {
        let work = FileManager.default.temporaryDirectory.appending(path: "SuperMacUpdate-\(UUID().uuidString)")
        let mount = work.appending(path: "mnt")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        guard Updater.run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path]) else {
            throw UpdateError("Couldn't open the downloaded update")
        }
        defer { _ = Updater.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        guard let app = FS.children(mount).first(where: { $0.pathExtension == "app" }) else { throw UpdateError("The update has no app inside") }
        let staged = work.appending(path: "Super Mac.app")
        guard Updater.run("/usr/bin/ditto", [app.path, staged.path]) else { throw UpdateError("Couldn't copy the update") }
        _ = Updater.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staged.path])

        guard let b = Bundle(url: staged), b.bundleIdentifier == Bundle.main.bundleIdentifier else {
            throw UpdateError("The download isn't Super Mac")
        }
        let v = b.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        guard v.compare(AppInfo.version, options: .numeric) == .orderedDescending else { throw UpdateError("The download isn't newer") }
        guard Updater.run("/usr/bin/codesign", ["--verify", "--deep", staged.path]) else { throw UpdateError("The update's signature is broken") }
        return staged
    }

    /// Puts the staged app where the running one is. Asks for the admin password only when that folder isn't writable.
    static func swap(staged: URL) async throws {
        let target = Bundle.main.bundleURL
        let parent = target.deletingLastPathComponent().path
        let old = target.path + ".old-update"
        let script = "rm -rf \(shellQuote(old)) && mv \(shellQuote(target.path)) \(shellQuote(old)) && "
            + "{ /usr/bin/ditto \(shellQuote(staged.path)) \(shellQuote(target.path)) && rm -rf \(shellQuote(old)); } "
            + "|| { rm -rf \(shellQuote(target.path)); mv \(shellQuote(old)) \(shellQuote(target.path)); exit 1; }"
        let ok: Bool
        if FileManager.default.isWritableFile(atPath: parent) {
            ok = await Task.detached { Updater.run("/bin/sh", ["-c", script]) }.value
        } else {
            ok = await runAsAdmin(script)
        }
        guard ok else { throw UpdateError("Couldn't replace the app. Try again, or download it from GitHub.") }
    }

    /// Opens the new copy as soon as this one has quit.
    static func relaunchWhenQuit() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do sleep 0.3; done; /usr/bin/open \"$2\"",
                       "sh", "\(getpid())", Bundle.main.bundleURL.path]
        try? p.run()
    }

    @discardableResult
    nonisolated static func run(_ tool: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

/// A small pill in the sidebar when a new version is waiting.
struct UpdatePill: View {
    @ObservedObject var updater = Updater.shared
    let open: () -> Void
    var body: some View {
        if case .available(let tag) = updater.state {
            Button(action: open) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.mint)
                    Text("Update to \(tag)").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).opacity(0.5)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .glass(14, tint: .mint)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }
    }
}
