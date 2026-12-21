import AppKit
import Combine
import CryptoKit
import Foundation
import ThermalKit

/// In-app update from GitHub Releases.
///
/// Checks `releases/latest` at launch and every 6 hours (no token, no data sent beyond the
/// request). On the user's click it downloads `ThermoBar-<version>.zip` and its `.sha256`,
/// checks the digest, the code signature, the bundle id and the version, swaps the app in place
/// and relaunches. Quitting runs the usual hand-back of the fans to macOS. Each build has its own
/// code hash, so the helper refuses the new build; if fan control was on, the relaunched app
/// reinstalls the helper (one password prompt), which the user is told about before updating.
@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()
    /// Where releases come from: the only place to change to move the update source.
    nonisolated static let repository = "hyoj0942/ThermoBar"

    enum Phase: Equatable {
        case idle
        case checking
        case downloading
        case failed(String)
    }

    @Published private(set) var available: ReleaseInfo?
    @Published private(set) var phase: Phase = .idle
    /// Result of the last check the user started from Settings.
    @Published private(set) var checkResult: String?

    let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    private static let reinstallKey = "reinstallHelperAfterUpdate"
    /// Conditional requests: a 304 costs nothing against GitHub's unauthenticated rate limit.
    private static let etagKey = "updateETag"
    private static let bodyKey = "updateReleaseJSON"
    private var timer: Timer?
    private var helperWatch: AnyCancellable?

    var isBusy: Bool { phase == .checking || phase == .downloading }

    private init() {}

    /// Launch: resume a helper reinstall left by an update, then check now and every 6 hours.
    /// Only a real ThermoBar.app can update itself (not a bare `swift run` executable).
    private var isUpdatableBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier == "io.thermobar.app"
            && Bundle.main.infoDictionary?["CFBundleShortVersionString"] != nil
    }

    func start() {
        guard isUpdatableBundle else { return }
        resumeHelperAfterUpdate()
        MainRunLoop.after(5) { [weak self] in self?.automaticCheck() }
        let timer = Timer(timeInterval: 6 * 3600, repeats: true) { _ in
            MainActor.assumeIsolated { Updater.shared.automaticCheck() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func automaticCheck() {
        guard AppSettings.shared.checkForUpdates else { return }
        check(userInitiated: false)
    }

    // MARK: Check

    func check(userInitiated: Bool) {
        guard !isBusy, isUpdatableBundle else { return }
        if userInitiated { checkResult = nil }
        if case .failed = phase { phase = .idle }
        phase = .checking
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repository)/releases/latest")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ThermoBar/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let defaults = UserDefaults.standard
        let cachedBody = defaults.data(forKey: Self.bodyKey)
        if cachedBody != nil, let etag = defaults.string(forKey: Self.etagKey) {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        let current = currentVersion
        URLSession.shared.dataTask(with: request) { data, response, error in
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            let etag = http?.value(forHTTPHeaderField: "ETag")
            // 304: unchanged since the last answer, which is kept for exactly this.
            let body = status == 200 ? data : status == 304 ? cachedBody : nil
            let release = body.flatMap { ReleaseInfo.parse($0, repository: Self.repository) }
            let problem: UpdateError? = error.map { UpdateError(verbatim: $0.localizedDescription) }
                ?? (body != nil ? (release == nil ? UpdateError("no usable release was found") : nil)
                                : UpdateError("the server answered HTTP %@", String(status)))
            MainRunLoop.perform {
                let updater = Updater.shared
                if status == 200, let data, let etag {
                    UserDefaults.standard.set(etag, forKey: Self.etagKey)
                    UserDefaults.standard.set(data, forKey: Self.bodyKey)
                }
                updater.phase = .idle
                if let release, ReleaseInfo.isNewer(release.version, than: current) {
                    updater.available = release
                    if userInitiated { updater.checkResult = tr("ThermoBar %@ is available.", release.version) }
                } else if let problem {
                    // Quiet for automatic checks: an offline Mac is not an error worth showing.
                    if userInitiated { updater.checkResult = tr("Couldn't check for updates: %@", problem.localized) }
                } else {
                    updater.available = nil
                    if userInitiated { updater.checkResult = tr("ThermoBar is up to date.") }
                }
            }
        }.resume()
    }

    // MARK: Install

    /// What stops an in-place update, checked before anything is downloaded.
    private func preflight() -> String? {
        let app = Bundle.main.bundleURL
        if app.path.contains("/AppTranslocation/") {
            return tr("Move ThermoBar.app to the Applications folder, open it from there, then try again.")
        }
        let fm = FileManager.default
        guard fm.isWritableFile(atPath: app.deletingLastPathComponent().path), fm.isWritableFile(atPath: app.path) else {
            return tr("ThermoBar can't replace itself in %@. Download the update from GitHub instead.",
                      app.deletingLastPathComponent().path)
        }
        return nil
    }

    /// The helper's password dialog or install script is running: an update would quit under it.
    var blockedByHelper: Bool { HelperClient.shared.installing || HelperClient.shared.pendingMode != nil }

    func install() {
        guard let release = available, !isBusy, isUpdatableBundle, !blockedByHelper else { return }
        if let problem = preflight() { phase = .failed(problem); return }
        phase = .downloading
        let app = Bundle.main.bundleURL
        let bundleID = Bundle.main.bundleIdentifier ?? "io.thermobar.app"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Self.prepare(release, replacing: app, bundleID: bundleID) }
            MainRunLoop.perform { Updater.shared.finishInstall(result, release: release) }
        }
    }

    private func finishInstall(_ result: Result<(URL, URL), Error>, release: ReleaseInfo) {
        let app = Bundle.main.bundleURL
        do {
            let (newApp, workDir) = try result.get()
            defer { try? FileManager.default.removeItem(at: workDir) }
            if blockedByHelper {   // the user started a helper install while downloading
                phase = .failed(tr("Finish setting up the fan helper, then update again."))
                return
            }
            // Same volume (the work folder was made next to the app): the swap is a rename.
            _ = try FileManager.default.replaceItemAt(app, withItemAt: newApp, backupItemName: nil, options: [])
        } catch {
            phase = .failed(tr("Update failed: %@", Self.describe(error)))
            return
        }
        let helper = HelperClient.shared
        if helper.isInstalled, helper.policy.mode != .systemAuto {
            UserDefaults.standard.set(true, forKey: Self.reinstallKey)
        }
        relaunch(app)
    }

    /// Download, verify and unpack off the main thread. Returns the new app and the work folder.
    nonisolated private static func prepare(_ release: ReleaseInfo, replacing app: URL,
                                            bundleID: String) throws -> (URL, URL) {
        let fm = FileManager.default
        let work = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                              appropriateFor: app, create: true)
        do {
            let zip = work.appendingPathComponent(release.zipName)
            try download(release.zip, to: zip)
            let sums = work.appendingPathComponent(release.zipName + ".sha256")
            try download(release.checksum, to: sums)
            return (try verifyAndUnpack(zip: zip, checksumFile: sums, release: release, work: work, bundleID: bundleID), work)
        } catch {
            try? fm.removeItem(at: work)
            throw error
        }
    }

    /// Everything after the download: digest, unzip, signature, bundle id and version.
    nonisolated static func verifyAndUnpack(zip: URL, checksumFile sums: URL, release: ReleaseInfo,
                                            work: URL, bundleID: String) throws -> URL {
            let listed = try String(contentsOf: sums, encoding: .utf8)
            guard let expected = ReleaseInfo.expectedDigest(in: listed, for: release.zipName) else {
                throw UpdateError("the checksum file does not list %@", release.zipName)
            }
            let actual = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw UpdateError("checksum mismatch") }

            let unpacked = work.appendingPathComponent("unpacked")
            try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path], failure: "could not unzip the update")
            let newApp = unpacked.appendingPathComponent("ThermoBar.app")
            try run("/usr/bin/codesign", ["--verify", "--strict", "--deep", newApp.path],
                    failure: "the update's code signature is not valid")
            guard let info = Bundle(url: newApp)?.infoDictionary,
                  info["CFBundleIdentifier"] as? String == bundleID,
                  info["CFBundleShortVersionString"] as? String == release.version else {
                throw UpdateError("the downloaded app is not ThermoBar %@", release.version)
            }
            return newApp
    }

    /// `--selftest-update <zip> <sha256 file> <version> <target app>`: the verify-and-swap half of an
    /// update against local files and a throwaway copy of the app. Prints PASS or FAIL and exits.
    static func runSelfTest(_ args: [String]) -> Never {
        guard args.count == 4 else { print("FAIL usage"); exit(2) }
        let zip = URL(fileURLWithPath: args[0]), sums = URL(fileURLWithPath: args[1])
        let target = URL(fileURLWithPath: args[3])
        let release = ReleaseInfo(version: args[2], zip: zip, checksum: sums, page: zip)
        do {
            let work = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                   appropriateFor: target, create: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let newApp = try verifyAndUnpack(zip: zip, checksumFile: sums, release: release, work: work,
                                             bundleID: "io.thermobar.app")
            _ = try FileManager.default.replaceItemAt(target, withItemAt: newApp, backupItemName: nil, options: [])
            let version = Bundle(url: target)?.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
            print("PASS swapped in \(version)")
            exit(0)
        } catch {
            print("FAIL \(describe(error))")
            exit(1)
        }
    }

    nonisolated private static func download(_ url: URL, to destination: URL) throws {
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        let task = URLSession.shared.downloadTask(with: URLRequest(url: url, timeoutInterval: 60)) { file, response, error in
            defer { done.signal() }
            if let error { failure = error; return }
            guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else {
                failure = UpdateError("the server answered HTTP %@", String((response as? HTTPURLResponse)?.statusCode ?? 0))
                return
            }
            // The temporary file is deleted when this handler returns: move it now.
            do { try FileManager.default.moveItem(at: file, to: destination) } catch { failure = error }
        }
        task.resume()
        if done.wait(timeout: .now() + 120) == .timedOut {
            task.cancel()
            throw UpdateError("download timed out")
        }
        if let failure { throw failure }
    }

    nonisolated private static func run(_ tool: String, _ arguments: [String], failure: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError(failure) }
    }

    /// Waits for this process to exit (so the fans are handed back first), then opens the new app.
    private func relaunch(_ app: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$0\"", app.path]
        do {
            try process.run()
        } catch {
            phase = .failed(tr("Updated. Open ThermoBar again to finish."))
            return
        }
        NSApp.terminate(nil)
    }

    // MARK: After an update

    /// The new build has a new code hash, so the helper refuses it. If fan control was on before
    /// the update, reinstall the helper once the refusal shows (the user was told before updating).
    private func resumeHelperAfterUpdate() {
        guard UserDefaults.standard.bool(forKey: Self.reinstallKey) else { return }
        UserDefaults.standard.removeObject(forKey: Self.reinstallKey)
        let helper = HelperClient.shared
        helperWatch = helper.$state
            .receive(on: RunLoop.main)
            .first { state in
                if case .failed = state { return true }
                return state == .connected || state == .notInstalled
            }
            .timeout(.seconds(30), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.helperWatch = nil } receiveValue: { state in
                if case .failed = state, HelperClient.shared.policy.mode != .systemAuto {
                    HelperClient.shared.reinstall()
                }
            }
    }

    nonisolated private static func describe(_ error: Error) -> String {
        (error as? UpdateError)?.localized ?? error.localizedDescription
    }
}

/// An English format key plus arguments, translated when shown.
private struct UpdateError: Error {
    let format: String
    let arguments: [String]
    let verbatim: Bool
    init(_ format: String, _ arguments: String...) { self.format = format; self.arguments = arguments; verbatim = false }
    init(verbatim text: String) { format = text; arguments = []; verbatim = true }
    var localized: String { verbatim ? format : String(format: tr(format), arguments: arguments) }
}
