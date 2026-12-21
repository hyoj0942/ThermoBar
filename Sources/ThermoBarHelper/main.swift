import FanControlKit
import Foundation
import IOKit
import IOKit.pwr_mgt
import Security
@_spi(Privileged) import ThermalKit

// Root launch daemon: the only process that writes fan keys.
// Every path that loses the app — disconnect, expired lease, SIGTERM, sleep, restart after a
// crash — ends in `releaseAll`, which hands the fans back to macOS.

func log(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
}

guard getuid() == 0 else {
    log("ThermoBarHelper must run as root (launchd daemon)")
    exit(1)
}

final class HelperService: NSObject, NSXPCListenerDelegate, ThermoBarHelperXPC {
    let queue = DispatchQueue(label: "io.thermobar.helper.control")
    let loop: ControlLoop
    /// Accepted connections, keyed by identity. The value is true once the connection has
    /// successfully called us (i.e. passed the code-signing check): only those count as "the app
    /// is present". Entries are added before the connection resumes, so a late `noteClient` can
    /// never re-add a connection that was already invalidated.
    private var clients: [ObjectIdentifier: Bool] = [:]

    private func noteClient() {
        guard let current = NSXPCConnection.current() else { return }
        let id = ObjectIdentifier(current)
        queue.async {
            if self.clients[id] != nil { self.clients[id] = true }
        }
    }
    private var leaseExpiry = Date.distantPast
    private var sleeping = false
    private var timer: DispatchSourceTimer?
    let requirement: String?

    init(smc: SMCConnection, requirement: String?) {
        loop = ControlLoop(smc: smc, log: log)
        self.requirement = requirement
        super.init()
    }

    func start() {
        queue.sync {
            if loop.controller.isDirty() {
                log("startup: fans were left in manual mode, returning them to macOS")
                loop.releaseAll(force: true)
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        guard !sleeping, !loop.terminated else { return }
        let active = clients.values.contains(true) && Date() < leaseExpiry
        loop.tick(sessionActive: active)
    }

    /// Final shutdown. The cancel flag first aborts any acquire in progress (within ~50 ms), so
    /// the queue is free quickly; the process exits from inside the queue so no tick can follow.
    func terminate(reason: String) -> Never {
        loop.controller.cancel.set(true)
        queue.sync {
            timer?.cancel()
            log("release: \(reason)")
            loop.terminate()
            exit(0)
        }
        exit(0)
    }

    func setSleeping(_ value: Bool) {
        if value { loop.controller.cancel.set(true) }
        queue.sync {
            sleeping = value
            if value {
                loop.releaseAll()
            } else {
                loop.controller.cancel.set(false)
            }
        }
    }

    // MARK: NSXPCListenerDelegate

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard requirement != nil else {
            log("rejecting client: no client requirement installed")
            return false
        }
        connection.exportedInterface = NSXPCInterface(with: ThermoBarHelperXPC.self)
        connection.exportedObject = self
        let id = ObjectIdentifier(connection)
        queue.async { self.clients[id] = false }   // enqueued before any message or invalidation
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.clients[id] = nil
                if !self.clients.values.contains(true) {
                    log("client disconnected: returning fans to macOS")
                    self.loop.releaseAll()
                }
            }
        }
        connection.resume()
        return true
    }

    // MARK: ThermoBarHelperXPC

    func setPolicy(_ policyJSON: Data, withReply reply: @escaping (String?) -> Void) {
        guard let policy = try? HelperCoding.decoder.decode(FanPolicy.self, from: policyJSON) else {
            reply("invalid policy")
            return
        }
        guard let policy = policy.validated() else {
            reply("policy values out of range")
            return
        }
        noteClient()
        queue.async {
            self.leaseExpiry = Date().addingTimeInterval(HelperConstants.leaseSeconds)
            self.loop.setPolicy(policy)
            reply(nil)
        }
    }

    func renewLease() {
        noteClient()
        queue.async { self.leaseExpiry = Date().addingTimeInterval(HelperConstants.leaseSeconds) }
    }

    func status(withReply reply: @escaping (Data) -> Void) {
        queue.async {
            reply((try? HelperCoding.encoder.encode(self.loop.status())) ?? Data())
        }
    }

    func releaseFans(withReply reply: @escaping () -> Void) {
        loop.controller.cancel.set(true)   // abort a slow acquire so the release is prompt
        queue.async {
            self.loop.controller.cancel.set(false)
            var released = self.loop.policy   // keep the user's emergency limit; only the mode changes
            released.mode = .systemAuto
            self.loop.setPolicy(released)
            self.loop.releaseAll()
            reply()
        }
    }
}

// MARK: Client requirement

/// Reads the requirement written by the installer and checks it compiles, because
/// `setConnectionCodeSigningRequirement` raises an uncatchable exception on bad input.
func loadRequirement() -> String? {
    guard let raw = try? String(contentsOfFile: HelperConstants.requirementPath, encoding: .utf8) else { return nil }
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    var req: SecRequirement?
    guard SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess else {
        log("client requirement does not compile: \(text)")
        return nil
    }
    return text
}

// MARK: Startup

let smc: SMCConnection
do { smc = try SMCConnection() } catch {
    log("cannot open AppleSMC: \(error)")
    exit(1)
}

let requirement = loadRequirement()
let service = HelperService(smc: smc, requirement: requirement)
service.start()

// SIGTERM (launchctl bootout, shutdown) and SIGINT: release first, then exit.
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT, SIGHUP] {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler { service.terminate(reason: "signal \(sig)") }
    source.resume()
    signalSources.append(source)
}

// IOKit message macros are not imported into Swift (iokit_common_msg); values from IOMessage.h.
let messageCanSystemSleep: UInt32 = 0xE000_0270
let messageSystemWillSleep: UInt32 = 0xE000_0280
let messageSystemHasPoweredOn: UInt32 = 0xE000_0300

// Sleep: release before the system sleeps; the loop re-acquires after wake if still wanted.
var rootPort: io_connect_t = 0
var notifier: io_object_t = 0
var notifyPort: IONotificationPortRef?
rootPort = IORegisterForSystemPower(nil, &notifyPort, { _, _, messageType, argument in
    switch messageType {
    case messageSystemWillSleep:
        service.setSleeping(true)
        log("system will sleep: fans returned to macOS")
        IOAllowPowerChange(rootPort, Int(bitPattern: argument))
    case messageCanSystemSleep:
        IOAllowPowerChange(rootPort, Int(bitPattern: argument))
    case messageSystemHasPoweredOn:
        service.setSleeping(false)
        log("system woke")
    default:
        break
    }
}, &notifier)
if rootPort != 0, let notifyPort {
    IONotificationPortSetDispatchQueue(notifyPort, DispatchQueue(label: "io.thermobar.helper.power"))
} else {
    log("warning: could not register for sleep notifications")
}

let listener = NSXPCListener(machServiceName: HelperConstants.machServiceName)
let delegate = service
listener.delegate = delegate
if let requirement {
    listener.setConnectionCodeSigningRequirement(requirement)
    log("helper started; accepting clients matching: \(requirement)")
} else {
    log("helper started without a client requirement: all connections will be rejected")
}
listener.resume()
dispatchMain()
