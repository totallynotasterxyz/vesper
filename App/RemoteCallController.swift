import Foundation
import UIKit

/// Admission/drain gate mirrored from lara's CHRemote operation gate.
/// `beginDrain()` runs on the main thread at teardown; in-flight operations
/// call `endOperation()` when done and cleanup waits in `waitDrain()` off-main.
final class RCOperationGate {
    private let condition = NSCondition()
    private var activeCount = 0
    private var draining = false

    func beginOperation() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !draining else { return false }
        activeCount += 1
        return true
    }

    func endOperation() {
        condition.lock()
        if activeCount > 0 {
            activeCount -= 1
            if activeCount == 0 { condition.broadcast() }
        }
        condition.unlock()
    }

    func beginDrain() {
        condition.lock()
        draining = true
        condition.unlock()
    }

    func waitDrain() {
        condition.lock()
        draining = true
        while activeCount > 0 {
            condition.wait()
        }
        condition.unlock()
    }

    func resume() {
        condition.lock()
        draining = false
        condition.broadcast()
        condition.unlock()
    }
}

/// Thread-safe cancellation flag readable from the background connect queue.
final class RCCancelToken {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

private let remoteCallOptInKey = "vesper.remoteCall.experimentalOptIn"

/// Experimental, opt-in RemoteCall session controller.
///
/// Phase 1 only owns the transport lifecycle: connect + getpid self-test,
/// disconnect, and a confirmed one-way respring experiment. All RemoteCall
/// calls run off the main thread; lifecycle state changes stay on the main
/// actor. Memory-only SpringBoard effects live on top of this controller in a
/// later phase and must never survive a respring/reboot.
@MainActor
final class RemoteCallController: ObservableObject {
    /// Persisted experimental opt-in. Off by default; turning it off while a
    /// session is live starts a normal disconnect.
    @Published var optIn: Bool = UserDefaults.standard.bool(forKey: remoteCallOptInKey) {
        didSet {
            guard oldValue != optIn else { return }
            UserDefaults.standard.set(optIn, forKey: remoteCallOptInKey)
            if !optIn && (isConnected || isConnecting) && !isDisconnecting && !isRespawning {
                append("opt-in disabled; disconnecting RemoteCall")
                disconnect()
            }
        }
    }

    @Published private(set) var isConnecting = false {
        didSet { if oldValue != isConnecting { updateBackgroundAssertion() } }
    }
    @Published private(set) var isConnected = false
    @Published private(set) var isDisconnecting = false {
        didSet { if oldValue != isDisconnecting { updateBackgroundAssertion() } }
    }
    @Published private(set) var isRespawning = false {
        didSet { if oldValue != isRespawning { updateBackgroundAssertion() } }
    }
    @Published private(set) var leaseHeld = false
    @Published private(set) var respringSent = false
    @Published private(set) var targetPID: pid_t = 0
    @Published private(set) var targetTaskAddr: UInt64 = 0
    @Published private(set) var statusLine = "Not connected."
    @Published private(set) var lastError: String?
    @Published private(set) var logs: [String] = []

    private nonisolated static let maxLogLines = 160
    private nonisolated static let connectQueue = DispatchQueue(label: "com.totallynotasterxyz.vesper.remote-connect",
                                                                qos: .userInitiated)
    private nonisolated static let cleanupQueue = DispatchQueue(label: "com.totallynotasterxyz.vesper.remote-cleanup",
                                                                qos: .userInitiated)
    private nonisolated static let workQueue = DispatchQueue(label: "com.totallynotasterxyz.vesper.remote-work",
                                                             qos: .userInitiated)
    private nonisolated static let respringQueue = DispatchQueue(label: "com.totallynotasterxyz.vesper.remote-respring",
                                                                 qos: .userInitiated)

    private let gate = RCOperationGate()
    private var transport: VSRCTransport?
    private var connectToken: RCCancelToken?
    private var generation: UInt64 = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundAssertionExpired = false

    // MARK: - Derived state

    var isBusy: Bool {
        isConnecting || isDisconnecting || isRespawning
    }

    /// True whenever applying a new offsets profile would race a live or
    /// starting session. Manual profile Refresh is disabled while this holds.
    var blocksProfileRefresh: Bool {
        isConnected || isConnecting || isDisconnecting || isRespawning ||
            transport != nil
    }

    var canRespring: Bool {
        optIn && isConnected && !isBusy && transport != nil
    }

    // MARK: - Connect

    func connect(access: AccessModel, profile: RemoteProfileStore) {
        guard !isConnecting, !isConnected, !isDisconnecting, !isRespawning else { return }
        guard !respringSent else {
            lastError = "A RemoteCall respring was already requested. Relaunch Vesper (and respring or reboot if SpringBoard did not restart) before reconnecting."
            return
        }
        guard transport == nil else { return }
        guard optIn else {
            lastError = "Enable the experimental RemoteCall opt-in first."
            return
        }
        guard access.isReady else {
            lastError = "Prepare Access first — RemoteCall needs the live Terminus kernel session."
            return
        }
        guard profile.isApplied, !profile.isBusy else {
            lastError = profile.isBusy
                ? "Wait for the signed profile to finish loading."
                : "No verified signed offsets profile is applied. Tap Refresh while online."
            return
        }
        guard vesper_remote_profile_is_applied() else {
            lastError = "The signed offsets profile is not applied for this build."
            return
        }

        lastError = nil
        respringSent = false
        statusLine = "Preparing kernel lease and RemoteCall session for SpringBoard…"
        append("connect: acquiring kernel-session lease")
        isConnecting = true
        let token = RCCancelToken()
        connectToken = token
        generation &+= 1
        let gen = generation
        gate.resume()

        Self.connectQueue.async { [weak self] in
            if token.isCancelled || self == nil {
                DispatchQueue.main.async {
                    self?.finishConnectStartFailure(gen: gen, message: "RemoteCall connect was cancelled.")
                }
                return
            }
            let leaseStatus = vesper_kernel_lease_acquire()
            if leaseStatus != 0 {
                let message = "Kernel lease failed (\(leaseStatus)). Prepare Access first, then retry."
                DispatchQueue.main.async {
                    self?.finishConnectStartFailure(gen: gen, message: message)
                }
                return
            }
            // Cancel may arrive while the lease or init is still pending. Do
            // not start a new remote session just to throw it away.
            if token.isCancelled || self == nil {
                vesper_kernel_lease_release()
                DispatchQueue.main.async {
                    self?.finishConnectStartFailure(gen: gen, message: "RemoteCall connect was cancelled.")
                }
                return
            }
            guard let rc = VSRCTransport(processName: "SpringBoard", migBypass: false) else {
                let raw = VSRCTransport.lastInitError() ?? "RemoteCall init failed without an error message."
                vesper_kernel_lease_release()
                let message = Self.friendlyError(raw, stage: "init")
                DispatchQueue.main.async {
                    self?.finishConnectStartFailure(gen: gen, message: message)
                }
                return
            }
            // probe isTargetAlive/broken on the connect queue: isTargetAlive
            // performs kernel reads and process lookups, so never run it on
            // the main actor.
            let broken = rc.isBroken
            let alive = rc.isTargetAlive
            let pid = rc.pid
            DispatchQueue.main.async {
                guard let self else {
                    // Controller is gone: tear the unpublished session down
                    // off-main and do not leak the kernel lease.
                    Self.cleanupQueue.async {
                        _ = rc.destroySession()
                        vesper_kernel_lease_release()
                    }
                    return
                }
                self.finishConnectInit(gen: gen, rc: rc, broken: broken,
                                       alive: alive, pid: pid)
            }
        }
    }

    private func finishConnectStartFailure(gen: UInt64, message: String) {
        let stale = gen != generation
        if gen == generation { connectToken = nil }
        isConnecting = false
        if isDisconnecting { isDisconnecting = false }
        gate.resume()
        if stale {
            statusLine = "Disconnected."
            append("connect cancelled")
        } else {
            statusLine = "RemoteCall session failed."
            lastError = message
            append("connect failed: \(message)")
        }
    }

    private func finishConnectInit(gen: UInt64, rc: VSRCTransport,
                                   broken: Bool, alive: Bool, pid: pid_t) {
        guard gen == generation, isConnecting, !isDisconnecting, !isRespawning else {
            discardStaleTransport(rc)
            return
        }

        connectToken = nil
        if broken || !alive || pid <= 0 {
            let raw = rc.lastErrorDetail ?? (broken
                ? "RemoteCall session is broken after init."
                : "SpringBoard is not alive after init.")
            let message = Self.friendlyError(raw, stage: "init")
            lastError = message
            statusLine = "RemoteCall session failed."
            append("connect failed: \(raw)")
            // Stay busy through teardown so a second Connect or profile
            // Refresh cannot race the cleanupQueue and its kernel lease.
            isDisconnecting = true
            isConnecting = false
            leaseHeld = false
            targetPID = 0
            targetTaskAddr = 0
            let gate = self.gate
            gate.beginDrain()
            Self.cleanupQueue.async { [weak self] in
                let destroyStatus = rc.destroySession()
                vesper_kernel_lease_release()
                DispatchQueue.main.async {
                    guard let self else { return }
                    if destroyStatus != 0 {
                        self.lastError = "\(message)\nSession was quarantined (destroy status \(destroyStatus)); respring or reboot before reconnecting."
                    }
                    self.isDisconnecting = false
                    gate.resume()
                    self.statusLine = "RemoteCall session failed."
                    self.append("failed init session destroyed (status \(destroyStatus))")
                }
            }
            return
        }

        guard gate.beginOperation() else {
            let message = "RemoteCall operation gate is draining."
            lastError = message
            statusLine = "RemoteCall session cancelled."
            isDisconnecting = true
            isConnecting = false
            leaseHeld = false
            targetPID = 0
            targetTaskAddr = 0
            let gate = self.gate
            gate.beginDrain()
            Self.cleanupQueue.async { [weak self] in
                let destroyStatus = rc.destroySession()
                vesper_kernel_lease_release()
                DispatchQueue.main.async {
                    guard let self else { return }
                    if destroyStatus != 0 {
                        self.lastError = "\(message)\nSession was quarantined (destroy status \(destroyStatus)); respring or reboot before reconnecting."
                    }
                    self.isDisconnecting = false
                    gate.resume()
                    self.statusLine = "RemoteCall session cancelled."
                    self.append("adopted session discarded (status \(destroyStatus))")
                }
            }
            return
        }

        transport = rc
        leaseHeld = true
        targetPID = pid
        targetTaskAddr = rc.taskAddr
        statusLine = "Testing RemoteCall with getpid()…"
        append("session initialized for SpringBoard pid \(pid); running getpid self-test")

        let gate = self.gate
        Self.workQueue.async { [weak self] in
            let ok = rc.selfTest()
            let detail = rc.lastErrorDetail
            let brokenNow = rc.isBroken
            let aliveNow = rc.isTargetAlive
            DispatchQueue.main.async {
                gate.endOperation()
                self?.finishSelfTest(gen: gen, ok: ok, detail: detail,
                                     broken: brokenNow, alive: aliveNow)
            }
        }
    }

    private func finishSelfTest(gen: UInt64, ok: Bool, detail: String?, broken: Bool, alive: Bool) {
        guard gen == generation, isConnecting, !isDisconnecting, !isRespawning,
              let rc = transport else {
            // Stale self-test: disconnect/respring cleanup already owns rc.
            return
        }

        connectToken = nil
        if ok && !broken && alive {
            isConnecting = false
            isConnected = true
            leaseHeld = true
            targetPID = rc.pid
            targetTaskAddr = rc.taskAddr
            lastError = nil
            statusLine = "Connected to SpringBoard (pid \(rc.pid))."
            append("connected: SpringBoard pid \(rc.pid) task 0x\(String(rc.taskAddr, radix: 16))")
            return
        }

        let raw = detail ?? (broken
            ? "RemoteCall session broke during the getpid self-test."
            : "RemoteCall getpid self-test returned an unexpected result.")
        let message = Self.friendlyError(raw, stage: "self-test")
        lastError = message
        statusLine = "RemoteCall self-test failed; cleaning up."
        append("self-test failed: \(raw)")

        transport = nil
        isDisconnecting = true
        isConnecting = false
        leaseHeld = false
        targetPID = 0
        targetTaskAddr = 0
        gate.beginDrain()

        let gate = self.gate
        Self.cleanupQueue.async { [weak self] in
            let destroyStatus = rc.destroySession()
            vesper_kernel_lease_release()
            DispatchQueue.main.async {
                guard let self else { return }
                if destroyStatus != 0 {
                    self.lastError = "\(message)\nSession was quarantined (destroy status \(destroyStatus)); respring or reboot before reconnecting."
                }
                self.isDisconnecting = false
                gate.resume()
                self.statusLine = "RemoteCall session failed."
                self.append("failed session cleaned up (destroy status \(destroyStatus))")
            }
        }
    }

    /// Cancels a connect whose init finished after a disconnect/background
    /// change. The session has not been published, so tear it down off-main
    /// and release the lease acquired for it.
    private func discardStaleTransport(_ rc: VSRCTransport) {
        // Own the busy state until cleanup finishes even if the caller that
        // invalidated the generation did not already set isDisconnecting.
        isDisconnecting = true
        isConnecting = false
        isConnected = false
        leaseHeld = false
        targetPID = 0
        targetTaskAddr = 0
        connectToken = nil
        let gate = self.gate
        gate.beginDrain()
        Self.cleanupQueue.async { [weak self] in
            let destroyStatus = rc.destroySession()
            vesper_kernel_lease_release()
            DispatchQueue.main.async {
                guard let self else { return }
                self.isDisconnecting = false
                gate.resume()
                if destroyStatus != 0 {
                    self.lastError = "Cancelled RemoteCall session could not be torn down cleanly (destroy status \(destroyStatus)); respring or reboot before reconnecting."
                }
                self.statusLine = destroyStatus == 0
                    ? "Disconnected."
                    : "Disconnected (session quarantined)."
                self.append("cancelled session discarded (destroy status \(destroyStatus))")
            }
        }
    }

    // MARK: - Disconnect

    func disconnect() {
        guard !isRespawning, !isDisconnecting else { return }
        guard isConnected || isConnecting || transport != nil else {
            statusLine = "Not connected."
            return
        }

        generation &+= 1
        connectToken?.cancel()
        gate.beginDrain()

        if let rc = transport {
            transport = nil
            let hadLease = leaseHeld
            leaseHeld = false
            isDisconnecting = true
            isConnected = false
            isConnecting = false
            targetPID = 0
            targetTaskAddr = 0
            statusLine = "Disconnecting RemoteCall…"
            append("disconnect: draining operations, destroying session, releasing lease")

            let gate = self.gate
            Self.cleanupQueue.async { [weak self] in
                gate.waitDrain()
                let destroyStatus = rc.destroySession()
                if hadLease { vesper_kernel_lease_release() }
                DispatchQueue.main.async {
                    guard let self else { return }
                    if destroyStatus != 0 {
                        self.lastError = "RemoteCall session teardown returned \(destroyStatus); respring or reboot before reconnecting."
                    }
                    self.isDisconnecting = false
                    gate.resume()
                    self.statusLine = destroyStatus == 0
                        ? "Disconnected."
                        : "Disconnected (session quarantined)."
                    self.append("disconnect complete: destroy status \(destroyStatus)")
                }
            }
        } else if isConnecting {
            // Init is still blocked on the background queue. Its completion
            // sees the bumped generation, discards the session and releases
            // the lease; keep the busy state until that happens.
            isDisconnecting = true
            statusLine = "Cancelling RemoteCall session…"
            append("disconnect requested while connecting; waiting for init to unwind")
        } else {
            gate.resume()
            isDisconnecting = false
            statusLine = "Not connected."
        }
    }

    // MARK: - Respring experiment

    /// One-way fire-and-forget respring: ask SpringBoard to call exit(0) via
    /// RemoteCall. The session is intentionally abandoned afterward (never
    /// destroyed against a dying/dead SpringBoard) and the kernel lease is
    /// released. Unproven on iOS 27 — the caller must confirm first.
    func respring() {
        guard optIn else {
            lastError = "Enable the experimental RemoteCall opt-in first."
            return
        }
        guard isConnected, !isBusy, let rc = transport else {
            lastError = "Connect to SpringBoard before requesting a respring."
            return
        }

        generation &+= 1
        gate.beginDrain()
        transport = nil
        let hadLease = leaseHeld
        leaseHeld = false
        isConnected = false
        isRespawning = true
        respringSent = false
        lastError = nil
        targetPID = 0
        targetTaskAddr = 0
        statusLine = "Sending one-way exit(0) to SpringBoard via RemoteCall…"
        append("respring: sending exit(0) to SpringBoard; session will be abandoned")

        let gate = self.gate
        Self.respringQueue.async { [weak self] in
            gate.waitDrain()
            let sent = rc.respringViaExit()
            if sent {
                let detail = rc.lastErrorDetail ?? ""
                rc.abandonSession()
                if hadLease { vesper_kernel_lease_release() }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isRespawning = false
                    self.respringSent = true
                    gate.resume()
                    self.statusLine = "Respring request sent via RemoteCall exit(0). If SpringBoard does not restart within ~30 seconds, reboot manually."
                    let suffix = detail.isEmpty ? "" : " (\(detail))"
                    self.append("respring: exit(0) dispatched; session abandoned without teardown\(suffix)")
                }
            } else {
                let raw = rc.lastErrorDetail ?? "exit(0) could not be dispatched."
                let message = Self.friendlyError(raw, stage: "respring")
                let destroyStatus = rc.destroySession()
                if hadLease { vesper_kernel_lease_release() }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.isRespawning = false
                    gate.resume()
                    if destroyStatus != 0 {
                        self.lastError = "Respring was not sent: \(message)\nSession was quarantined (destroy status \(destroyStatus)); respring or reboot before reconnecting."
                    } else {
                        self.lastError = "Respring was not sent: \(message)"
                    }
                    self.statusLine = "Respring request was not sent."
                    self.append("respring failed before dispatch: \(raw); teardown status \(destroyStatus)")
                }
            }
        }
    }

    // MARK: - Lifecycle

    /// Called from the app's scenePhase handler when Vesper becomes inactive
    /// or moves to the background. A live or starting session is torn down
    /// off-main so a suspended/killed app does not keep a parked SpringBoard
    /// exception session or kernel lease. Nothing auto-connects on return;
    /// the user must reconnect.
    func suspendForBackground() {
        guard !isRespawning else { return }
        guard isConnected || isConnecting || transport != nil else { return }
        append("app left foreground; tearing down RemoteCall")
        disconnect()
    }

    // MARK: - Helpers

    /// Keep a short UIKit background assertion while a connect, teardown or
    /// respring operation is in flight. Without it, moving Vesper to the
    /// background can suspend the cleanup queue mid-flight and leave the
    /// kernel-session lease or a synthetic SpringBoard session behind.
    private func updateBackgroundAssertion() {
        let busy = isConnecting || isDisconnecting || isRespawning
        if busy {
            guard backgroundTask == .invalid, !backgroundAssertionExpired else { return }
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "RemoteCall") { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.backgroundAssertionExpired = true
                    if self.backgroundTask != .invalid {
                        let task = self.backgroundTask
                        self.backgroundTask = .invalid
                        UIApplication.shared.endBackgroundTask(task)
                    }
                    self.append("background time expired while RemoteCall work was active")
                }
            }
        } else {
            backgroundAssertionExpired = false
            guard backgroundTask != .invalid else { return }
            let task = backgroundTask
            backgroundTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    private func append(_ message: String) {
        logs.append(message)
        if logs.count > Self.maxLogLines {
            logs.removeFirst(logs.count - Self.maxLogLines)
        }
    }

    private nonisolated static func friendlyError(_ raw: String, stage: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "RemoteCall \(stage) failed without an error message." : trimmed
        if base.contains("respring before reinitializing") {
            return "\(base)\nRespring or reboot the device before trying RemoteCall again."
        }
        return base
    }
}
