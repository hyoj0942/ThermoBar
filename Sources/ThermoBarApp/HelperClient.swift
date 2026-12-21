import AppKit
import Combine
import Foundation
import ThermalKit

/// App side of the root helper: install/remove it, push the fan policy, renew the lease.
@MainActor
final class HelperClient: ObservableObject {
    static let shared = HelperClient()

    enum State: Equatable {
        case notInstalled
        case connecting
        case connected
        case failed(String)
    }

    @Published private(set) var state: State = .notInstalled {
        didSet {
            guard state != oldValue else { return }
            if state != .connecting { retryingAfterFailure = false }
            updateActivity()
            checkPendingConnection()
        }
    }
    /// The password dialog is open or the install script is running.
    @Published private(set) var installing = false
    /// Mode the user picked that waits for the helper (install, then first connection).
    @Published private(set) var pendingMode: FanPolicy.Mode?
    /// One-line reason shown under the mode picker after a pick could not be applied.
    @Published private(set) var notice: Notice?

    enum Notice: Equatable {
        case reverted(ModeSelection.RevertReason)
        case reinstallFailed(String)
        case removeFailed(String)

        /// Built when shown, so it follows the current language.
        @MainActor var text: String {
            switch self {
            case .reverted(.passwordCancelled): return tr("Password cancelled — macOS keeps control of the fans.")
            case .reverted(.installFailed(let why)): return tr("Couldn't install the fan helper: %@", Self.reason(why))
            case .reverted(.helperUnreachable(let why)): return tr("Fan helper not reachable: %@", tr(why))
            case .reinstallFailed(let why): return tr("Couldn't reinstall the fan helper: %@", Self.reason(why))
            case .removeFailed(let why): return tr("Couldn't remove the fan helper: %@", Self.reason(why))
            }
        }

        /// The installer script's own messages are terse and English: say what to do instead.
        @MainActor private static func reason(_ raw: String) -> String {
            let known: [(String, String)] = [
                ("unexpected identity", "the helper inside the app is not signed as expected. Reinstall ThermoBar.app, then try again."),
                ("helper binary not found", "the app bundle is incomplete. Reinstall ThermoBar.app, then try again."),
                ("not an app bundle", "the app bundle is incomplete. Reinstall ThermoBar.app, then try again."),
                ("cdhash", "macOS could not read the app's signature. Reinstall ThermoBar.app, then try again."),
                ("signature check failed", "the app's signature is not valid. Reinstall ThermoBar.app, then try again."),
                ("launchctl", "macOS did not start the helper. Restart the Mac, then try again."),
            ]
            for (needle, message) in known where raw.localizedCaseInsensitiveContains(needle) { return tr(message) }
            return raw
        }
    }

    /// The × on a notice.
    func dismissNotice() { notice = nil }
    @Published private(set) var status: HelperStatus?
    @Published private(set) var message: String?
    @Published var policy: FanPolicy {
        didSet {
            guard policy != oldValue, !isPreview else { return }
            save()
            schedulePush()
            updateActivity()
        }
    }

    private var connection: NSXPCConnection?
    private var timer: Timer?
    private var pushWork: Timer?
    private var activity: NSObjectProtocol?
    /// Armed while a picked mode waits for the helper to answer; reverts after 10 s.
    private var connectionWait: Int?
    private var connectionWaitCounter = 0
    /// The current connection attempt is a heartbeat retry of a helper that had refused us.
    private var retryingAfterFailure = false
    private static let policyKey = "fanPolicy"
    /// Set by `previewConnected`: nothing is saved or sent while rendering previews.
    private var isPreview = false

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.policyKey),
           let saved = try? JSONDecoder().decode(FanPolicy.self, from: data), let valid = saved.validated() {
            policy = valid
        } else {
            policy = FanPolicy()
        }
        // Offscreen rendering must never talk to the real helper.
        if CommandLine.arguments.contains("--render-popover") || CommandLine.arguments.contains("--render-settings") {
            isPreview = true
            return
        }
        refreshInstallState()
        // Common modes, and called directly: the lease must be renewed while the menu bar
        // dashboard is open, when the main dispatch queue (and so `Task { @MainActor }`) waits.
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeat() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        updateActivity()
    }

    var isInstalled: Bool {
        FileManager.default.fileExists(atPath: HelperConstants.plistPath)
            && FileManager.default.fileExists(atPath: HelperConstants.helperPath)
    }

    var canControl: Bool { state == .connected }

    /// A connected helper older than protocol 2 ignores `emergencyLimit` and keeps 100 °C.
    var helperIgnoresEmergencyLimit: Bool { (status?.protocolVersion ?? HelperConstants.protocolVersion) < 2 }

    /// The limit the helper actually enforces (for the chart line).
    var effectiveEmergencyLimit: Double {
        helperIgnoresEmergencyLimit ? FanPolicy.defaultEmergencyLimit : policy.emergencyLimit
    }

    /// What the mode picker shows: the pending pick while installing, else the saved mode.
    var displayedMode: FanPolicy.Mode { pendingMode ?? policy.mode }

    // MARK: Mode selection (installs the helper on demand)

    func selectMode(_ mode: FanPolicy.Mode) {
        let helperState: ModeSelection.Helper
        switch state {
        case .connected: helperState = .connected
        case .connecting: helperState = retryingAfterFailure ? .failed : .connecting
        case .notInstalled: helperState = .notInstalled
        case .failed: helperState = .failed
        }
        perform(ModeSelection.select(mode, helper: helperState, installing: installing))
    }

    private func perform(_ action: ModeSelection.Action) {
        switch action {
        case .ignore:
            return
        case .apply(let mode):
            cancelConnectionWait()
            notice = nil
            pendingMode = nil
            policy.mode = mode
        case .installThenApply(let mode):
            cancelConnectionWait()
            notice = nil
            pendingMode = mode
            installing = true
            // Main queue on purpose: it waits until the menu bar dashboard has closed (it closes
            // itself when `installing` turns true), so the password dialog never opens inside it.
            // The dialog and the install script then run in a child process; the app stays responsive.
            DispatchQueue.main.async { [weak self] in self?.runInstallForPendingMode() }
        case .awaitConnection(let mode):
            notice = nil
            pendingMode = mode
            startConnectionWait()
            checkPendingConnection()
        case .revertToAuto(let reason):
            cancelConnectionWait()
            pendingMode = nil
            policy.mode = .systemAuto
            notice = .reverted(reason)
        }
    }

    private func runInstallForPendingMode() {
        guard let mode = pendingMode else { installing = false; return }
        if isPreview, case .some(.none) = simulatedInstall { return }   // preview: dialog "still open"
        runInstall { [weak self] result in
            guard let self else { return }
            self.installing = false
            switch result {
            case .installed:
                self.perform(.awaitConnection(mode))   // keep showing the pick until the helper answers
            case .cancelled, .failed:
                self.perform(ModeSelection.installFinished(result, requested: mode))
            }
        }
    }

    /// A picked mode waits for the helper: apply once connected, give it up if the helper refuses us.
    private func checkPendingConnection() {
        guard connectionWait != nil, let mode = pendingMode, !installing else { return }
        switch state {
        case .connected:
            perform(.apply(mode))
        case .failed(let reason):
            perform(ModeSelection.connectionFailed(reason: reason))
        case .notInstalled:
            perform(ModeSelection.connectionFailed(reason: "helper files are missing"))
        case .connecting:
            break
        }
    }

    private func startConnectionWait() {
        connectionWaitCounter += 1
        let token = connectionWaitCounter
        connectionWait = token
        MainRunLoop.after(10) { [weak self] in
            guard let self, self.connectionWait == token else { return }   // a newer wait or none
            self.perform(ModeSelection.connectionFailed(reason: "no answer within 10 s"))
        }
    }

    private func cancelConnectionWait() {
        connectionWait = nil
    }

    // MARK: Connection

    func refreshInstallState() {
        if isInstalled {
            if connection == nil { connect() }
        } else {
            connection?.invalidate()
            connection = nil
            state = .notInstalled
            status = nil
            message = nil
        }
    }

    private func connect() {
        state = .connecting
        message = nil   // each attempt starts clean; a failure sets it again
        let connection = NSXPCConnection(machServiceName: HelperConstants.machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: ThermoBarHelperXPC.self)
        let lost: () -> Void = { [weak self, weak connection] in
            MainRunLoop.perform {
                guard let self, let connection, self.connection === connection else { return }
                let wasConnected = self.state == .connected
                self.connection = nil
                self.status = nil
                if !self.isInstalled {
                    self.state = .notInstalled
                } else if self.privilegedProcess != nil {
                    // The install/remove script stops the helper on purpose; finishPrivileged reconnects.
                    self.state = .connecting
                } else if wasConnected {
                    self.connect()   // helper restarted (KeepAlive, wake): try again at once, no reinstall
                } else {
                    self.state = .failed("the helper refused this app build")
                }
            }
        }
        connection.invalidationHandler = lost
        connection.interruptionHandler = { [weak connection] in connection?.invalidate() }
        connection.resume()
        self.connection = connection
        push()
    }

    private func proxy() -> ThermoBarHelperXPC? {
        guard let conn = connection else { return nil }
        return conn.remoteObjectProxyWithErrorHandler { [weak self, weak conn] error in
            MainRunLoop.perform {
                // A late error from a connection we already dropped (reinstall, remove) is stale.
                guard let self, let conn, self.connection === conn else { return }
                self.message = error.localizedDescription
            }
        } as? ThermoBarHelperXPC
    }

    private func heartbeat() {
        if connection == nil {
            if isInstalled {
                let wasFailed: Bool
                if case .failed = state { wasFailed = true } else { wasFailed = false }
                connect()
                retryingAfterFailure = wasFailed
            } else {
                state = .notInstalled
                message = nil
            }
            return
        }
        guard let conn = connection, let proxy = proxy() else { return }
        proxy.renewLease()
        proxy.status { [weak self, weak conn] data in
            let status = try? HelperCoding.decoder.decode(HelperStatus.self, from: data)
            MainRunLoop.perform {
                // Replies from a connection we already dropped must not overwrite the new state.
                guard let self, let status, let conn, self.connection === conn else { return }
                self.status = status
                if self.state != .connected { self.state = .connected; self.message = nil }
            }
        }
    }

    private func schedulePush() {
        pushWork?.invalidate()
        pushWork = MainRunLoop.after(0.3) { [weak self] in self?.push() }
    }

    private func push() {
        guard let conn = connection, let proxy = proxy(),
              let data = try? HelperCoding.encoder.encode(policy) else { return }
        proxy.setPolicy(data) { [weak self, weak conn] error in
            MainRunLoop.perform {
                guard let self, let conn, self.connection === conn else { return }
                if let error {
                    self.message = error
                } else {
                    self.message = nil   // the helper answered: older transport errors are stale
                    self.state = .connected
                }
                self.heartbeat()
            }
        }
    }

    /// Called on quit: ask the helper to hand the fans back and wait briefly for the answer.
    /// The helper also releases on its own when this connection closes.
    func releaseBeforeQuit() {
        guard let connection else { return }
        let done = DispatchSemaphore(value: 0)
        // Asynchronous proxy: the reply arrives on an XPC queue, so waiting here is bounded by the timeout.
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in done.signal() } as? ThermoBarHelperXPC
        proxy?.releaseFans { done.signal() }
        _ = done.wait(timeout: .now() + 1.5)
        connection.invalidate()
    }

    /// Keeps App Nap from delaying the lease renewal while we hold the fans.
    private func updateActivity() {
        let controlling = policy.mode != .systemAuto && state == .connected && !isPreview
        if controlling, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "ThermoBar fan control lease")
        } else if !controlling, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(policy) { UserDefaults.standard.set(data, forKey: Self.policyKey) }
    }

    /// Offscreen UI rendering only (`--render-popover --preview-control <mode>`): shows the
    /// connected controls without a helper. Never used in normal runs.
    func previewConnected(mode: FanPolicy.Mode) {
        timer?.invalidate()
        connection?.invalidate()
        connection = nil
        state = .connected
        policy.mode = mode
        status = HelperStatus(protocolVersion: HelperConstants.protocolVersion, controlStyle: "mode key + Ftst", policyMode: mode,
                              decision: mode == .rules ? "CPU ≥ 80° → 40%" : mode == .fixed ? "manual \(Int(policy.fixedPercent))%" : "System Auto",
                              emergency: nil, lostControlUntil: nil, lastError: nil,
                              fans: [.init(id: 0, held: mode != .systemAuto, targetRPM: 4521),
                                     .init(id: 1, held: mode != .systemAuto, targetRPM: 4521)])
    }

    // MARK: Install / remove (administrator password dialog)

    /// Footer "Reinstall Fan Helper…": same dialog, keeps the current mode.
    func reinstall() {
        guard !installing, pendingMode == nil else { return }
        installing = true
        DispatchQueue.main.async { [weak self] in
            self?.runInstall { [weak self] result in
                guard let self else { return }
                switch result {
                case .failed(let why): self.notice = .reinstallFailed(why)
                case .installed: self.notice = nil   // the mode carries over once it reconnects
                case .cancelled: break               // nothing changed
                }
                self.installing = false
            }
        }
    }

    /// Removing the helper also hands the fans back: the mode returns to System Auto.
    func uninstall() {
        guard !installing, pendingMode == nil, isInstalled,
              let script = Bundle.main.path(forResource: "helper-tool", ofType: "sh") else { return }
        installing = true   // disables Reinstall/Remove until the dialog is done
        // Next turn, like reinstall(): Settings redraws with the buttons disabled first.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.runPrivileged("\(self.quote(script)) uninstall", prompt: tr("ThermoBar wants to remove its fan helper.")) { [weak self] result in
                guard let self else { return }
                switch result {
                case .installed:   // removed; stopping the helper already handed the fans back to macOS
                    self.policy.mode = .systemAuto
                    self.notice = nil
                case .cancelled:
                    break           // nothing changed: the helper and the mode stay
                case .failed(let why):
                    self.notice = .removeFailed(why)
                }
                self.installing = false
            }
        }
    }

    /// Previews only: stands in for the password dialog so the flow can be rendered without installing.
    /// `nil` result = hold, as if the password dialog were still open.
    private var simulatedInstall: ModeSelection.InstallResult??
    private(set) var installAttempts = 0

    func simulateInstall(_ result: ModeSelection.InstallResult?) {
        precondition(isPreview, "simulated installs are for offscreen previews only")
        simulatedInstall = .some(result)
    }

    private func runInstall(_ completion: @escaping (ModeSelection.InstallResult) -> Void) {
        installAttempts += 1
        if isPreview { completion((simulatedInstall ?? nil) ?? .cancelled); return }   // previews never run the real installer
        guard let script = Bundle.main.path(forResource: "helper-tool", ofType: "sh") else {
            completion(.failed("helper-tool.sh missing from the app bundle"))
            return
        }
        runPrivileged("\(quote(script)) install \(quote(Bundle.main.bundlePath))",
                      prompt: tr("ThermoBar needs your password once to install its fan helper, a small system service that sets fan speeds."),
                      completion: completion)
    }

    /// The osascript child of a password dialog or install script still running.
    private var privilegedProcess: Process?

    /// Runs `command` as root through the standard administrator dialog, in a child `osascript`
    /// process. The dialog belongs to SecurityAgent, which comes to the front and takes the keyboard
    /// by itself (measured), and the main thread stays free: Finder can still reopen the app and the
    /// menu bar keeps updating while the user types. `completion` runs on the main thread, also
    /// while a menu is tracking.
    private func runPrivileged(_ command: String, prompt: String,
                               completion: @escaping (ModeSelection.InstallResult) -> Void) {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        }
        let source = "do shell script \"\(escape(command))\" with prompt \"\(escape(prompt))\" with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        // Drain stderr on its own thread until EOF, so the pipe never fills and stalls the child;
        // the termination handler waits for it, so no bytes are lost to a race.
        let collected = LockedData()
        let drained = DispatchSemaphore(value: 0)
        process.terminationHandler = { [weak self] finished in
            _ = drained.wait(timeout: .now() + 2)
            let status = finished.terminationStatus
            let text = String(decoding: collected.value, as: UTF8.self)
            MainRunLoop.perform {
                MainActor.assumeIsolated {
                    self?.finishPrivileged(ModeSelection.privilegedResult(exitStatus: status, stderr: text),
                                           completion: completion)
                }
            }
        }
        do {
            try process.run()
            privilegedProcess = process
            let reader = errors.fileHandleForReading
            DispatchQueue.global(qos: .utility).async {
                collected.append(reader.readDataToEndOfFile())
                drained.signal()
            }
        } catch {
            completion(.failed("could not start osascript: \(error.localizedDescription)"))
        }
    }

    /// Quit asked while the dialog or script runs: answered when it finishes (see AppDelegate).
    var isRunningPrivileged: Bool { privilegedProcess != nil }
    var quitWhenPrivilegedFinishes = false

    private func finishPrivileged(_ result: ModeSelection.InstallResult,
                                  completion: (ModeSelection.InstallResult) -> Void) {
        privilegedProcess = nil
        if quitWhenPrivilegedFinishes {
            // Let the root script finish rather than orphan it; then complete the deferred quit.
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        if result != .cancelled {   // cancelled: nothing changed, keep the live connection
            connection?.invalidate()
            connection = nil
            refreshInstallState()
        }
        completion(result)
    }

    private func quote(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

/// stderr bytes gathered from the pipe's reader thread and the termination handler.
private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ more: Data) { lock.lock(); data.append(more); lock.unlock() }
    var value: Data { lock.lock(); defer { lock.unlock() }; return data }
}
