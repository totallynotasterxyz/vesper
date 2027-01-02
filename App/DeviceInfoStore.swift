import Darwin
import Foundation
import SwiftUI
import UIKit

/// Read-only device, storage, thermal and Terminus status snapshot. Pure
/// public APIs and sysctls, so it can be opened at any time without preparing
/// access or opening a kernel session.
struct DeviceInfoRow: Identifiable {
    let id: String
    let label: String
    let value: String
    var tint: Color = VColor.text
}

struct DeviceInfoSection: Identifiable {
    let id: String
    let title: String
    let icon: String
    let rows: [DeviceInfoRow]
}

enum DeviceInfoOps {
    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    static func sysctlInt64(_ name: String) -> Int64? {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value
    }

    static func bytesText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func uptimeText(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 { return "\(days)d \(hours)h \(minutes)m" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    static func directoryStats(_ url: URL) -> (bytes: Int64, files: Int, newest: Date?) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return (0, 0, nil) }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let modified = attrs?[.modificationDate] as? Date
            return (size, 1, modified)
        }
        var bytes: Int64 = 0
        var files = 0
        var newest: Date?
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]) {
            for case let item as URL in enumerator {
                guard let values = try? item.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]) else { continue }
                if values.isRegularFile == true {
                    files += 1
                    bytes += Int64(values.fileSize ?? 0)
                }
                if let date = values.contentModificationDate, date > (newest ?? .distantPast) {
                    newest = date
                }
            }
        }
        return (bytes, files, newest)
    }

    static func storage() -> (total: Int64, free: Int64) {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        var total: Int64 = 0
        var free: Int64 = 0
        if let values = try? url.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]) {
            total = Int64(values.volumeTotalCapacity ?? 0)
            free = values.volumeAvailableCapacityForImportantUsage ?? 0
        }
        return (total, free)
    }

    struct DiskScan: Sendable {
        var total: Int64 = 0
        var free: Int64 = 0
        var docsBytes: Int64 = 0
        var docsFiles: Int = 0
        var backupBytes: Int64 = 0
        var backupFiles: Int = 0
        var cacheBytes: Int64 = 0
        var tokensCached: Bool = false
        var windowState: String = "none"
        var interruptedRuns: Int = 0
        var attemptsBlocked: Bool = false
        var ownershipGuardTripped: Bool = false
        var probeSummary: String? = nil
        var windowError: String = ""
        var ownershipError: String = ""
        var ownedJournalLines: Int? = nil
    }

    /// File-system sizing and bridge probes run completely off `@MainActor`.
    static func scanDisks(includeLiveProbe: Bool) -> DiskScan {
        var result = DiskScan()
        let store = storage()
        result.total = store.total
        result.free = store.free
        let fm = FileManager.default
        if let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let stats = directoryStats(documentsURL)
            result.docsBytes = stats.bytes
            result.docsFiles = stats.files
            let journalURL = documentsURL.appendingPathComponent("terminus_owned.txt")
            if let text = try? String(contentsOf: journalURL, encoding: .utf8) {
                result.ownedJournalLines = text.split(separator: "\n").count
            }
        }
        let backupStats = directoryStats(FileTools.backupsRoot())
        result.backupBytes = backupStats.bytes
        result.backupFiles = backupStats.files
        if let cachesURL = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            result.cacheBytes = directoryStats(cachesURL).bytes
        }
        result.tokensCached = vesper_tokens_cached_for_boot()
        result.windowState = vesper_misdb_window_state()
        result.interruptedRuns = vesper_interrupted_run_count()
        result.attemptsBlocked = vesper_attempts_blocked()
        result.ownershipGuardTripped = vesper_ownership_guard_tripped()
        result.windowError = vesper_misdb_window_error()
        result.ownershipError = vesper_ownership_error()
        if includeLiveProbe || vesper_has_sandbox_access() {
            result.probeSummary = vesper_sandbox_probe_summary()
        }
        return result
    }

    @MainActor
    static func sections(access: AccessModel, scan: DiskScan) -> [DeviceInfoSection] {
        let disks = scan
        var sections: [DeviceInfoSection] = []

        // Device
        let device = UIDevice.current
        let info = ProcessInfo.processInfo
        let machine = access.machine
        let build = access.build
        let os = "iOS \(access.osVersion) (\(build))"
        var deviceRows: [DeviceInfoRow] = [
            DeviceInfoRow(id: "name", label: "NAME", value: device.name),
            DeviceInfoRow(id: "machine", label: "MACHINE", value: machine),
            DeviceInfoRow(id: "model", label: "MODEL", value: sysctlString("hw.model") ?? device.model),
            DeviceInfoRow(id: "os", label: "SYSTEM", value: os),
            DeviceInfoRow(id: "cpu", label: "CPU", value: "\(info.activeProcessorCount) / \(info.processorCount) cores")
        ]
        if let cputype = sysctlInt64("hw.cputype") {
            deviceRows.append(DeviceInfoRow(id: "cputype", label: "CPU TYPE", value: "0x" + String(cputype, radix: 16)))
        }
        let physical = info.physicalMemory
        deviceRows.append(DeviceInfoRow(id: "ram", label: "MEMORY", value: bytesText(Int64(clamping: physical))))
        deviceRows.append(DeviceInfoRow(id: "uptime", label: "UPTIME", value: uptimeText(info.systemUptime)))
        sections.append(DeviceInfoSection(id: "device", title: "Device", icon: "iphone.gen3", rows: deviceRows))

        // Power & thermals
        var powerRows: [DeviceInfoRow] = []
        let level = device.batteryLevel
        let levelText = level >= 0 ? "\(Int((level * 100).rounded()))%" : "Unknown"
        switch device.batteryState {
        case .charging: powerRows.append(DeviceInfoRow(id: "battery", label: "BATTERY", value: "\(levelText) · charging", tint: VColor.signal))
        case .full: powerRows.append(DeviceInfoRow(id: "battery", label: "BATTERY", value: "\(levelText) · full", tint: VColor.signal))
        case .unplugged: powerRows.append(DeviceInfoRow(id: "battery", label: "BATTERY", value: "\(levelText) · on battery"))
        default: powerRows.append(DeviceInfoRow(id: "battery", label: "BATTERY", value: "\(levelText) · unplugged/unknown"))
        }
        let thermalText: String
        let thermalTint: Color
        switch info.thermalState {
        case .nominal: thermalText = "Nominal"; thermalTint = VColor.signal
        case .fair: thermalText = "Fair"; thermalTint = VColor.copper
        case .serious: thermalText = "Serious — slow down"; thermalTint = VColor.danger
        case .critical: thermalText = "Critical"; thermalTint = VColor.danger
        @unknown default: thermalText = "Unknown"; thermalTint = VColor.muted
        }
        powerRows.append(DeviceInfoRow(id: "thermal", label: "THERMAL", value: thermalText, tint: thermalTint))
        powerRows.append(DeviceInfoRow(id: "lowpower", label: "LOW POWER", value: info.isLowPowerModeEnabled ? "On" : "Off",
                                       tint: info.isLowPowerModeEnabled ? VColor.copper : VColor.text))
        sections.append(DeviceInfoSection(id: "power", title: "Power & Thermals", icon: "battery.75percent", rows: powerRows))

        // Storage & container
        var storageRows: [DeviceInfoRow] = [
            DeviceInfoRow(id: "storage-free", label: "FREE", value: "\(bytesText(disks.free)) of \(bytesText(disks.total))",
                          tint: disks.free < 500 * 1_048_576 ? VColor.copper : VColor.text),
            DeviceInfoRow(id: "docs", label: "DOCUMENTS", value: "\(bytesText(disks.docsBytes)) · \(disks.docsFiles) file(s)"),
            DeviceInfoRow(id: "backups", label: "MOD BACKUPS", value: "\(bytesText(disks.backupBytes)) · \(disks.backupFiles) file(s)"),
            DeviceInfoRow(id: "cache", label: "APP CACHES", value: bytesText(disks.cacheBytes))
        ]
        if let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            let appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
            storageRows.append(DeviceInfoRow(id: "app", label: "VESPER", value: "\(appVersion) (\(appBuild))"))
        }
        sections.append(DeviceInfoSection(id: "storage", title: "Storage", icon: "internaldrive", rows: storageRows))

        // Terminus / access
        var accessRows: [DeviceInfoRow] = [
            DeviceInfoRow(id: "support", label: "SUPPORT", value: access.supported ? "Supported" : "Unsupported build",
                          tint: access.supported ? VColor.signal : VColor.danger),
            DeviceInfoRow(id: "profile", label: "PROFILE", value: "\(access.profileSummary) · \(access.profileIsStatic ? "built-in" : "KPF auto")",
                          tint: access.profileIsStatic ? VColor.info : VColor.copper),
            DeviceInfoRow(id: "ready", label: "ACCESS", value: access.isReady ? "Live" : (access.isPreparing ? "Working…" : "Not prepared"),
                          tint: access.isReady ? VColor.signal : (access.isPreparing ? VColor.copper : VColor.muted)),
            DeviceInfoRow(id: "tokens", label: "TOKENS", value: disks.tokensCached ? "Cached for this boot" : "None"),
            DeviceInfoRow(id: "window", label: "PATH WINDOW", value: disks.windowState),
            DeviceInfoRow(id: "attempts", label: "ATTEMPTS", value: "\(disks.interruptedRuns) of 2\(disks.attemptsBlocked ? " · paused" : "")",
                          tint: disks.attemptsBlocked ? VColor.danger : VColor.text),
            DeviceInfoRow(id: "own-guard", label: "OWNERSHIP", value: disks.ownershipGuardTripped ? "Paused by guard" : "Guard clear",
                          tint: disks.ownershipGuardTripped ? VColor.danger : VColor.signal)
        ]
        if let probe = disks.probeSummary {
            accessRows.append(DeviceInfoRow(id: "probe", label: "LIVE PROBE", value: probe, tint: VColor.muted))
        }
        if !disks.windowError.isEmpty {
            accessRows.append(DeviceInfoRow(id: "window-err", label: "WINDOW ERR", value: disks.windowError, tint: VColor.danger))
        }
        if !disks.ownershipError.isEmpty {
            accessRows.append(DeviceInfoRow(id: "own-err", label: "OWNERSHIP ERR", value: disks.ownershipError, tint: VColor.danger))
        }
        if let lines = disks.ownedJournalLines {
            accessRows.append(DeviceInfoRow(id: "journal", label: "OWNED PATHS", value: "\(lines) journaled in terminus_owned.txt"))
        }
        if let status = access.persistedStatus {
            accessRows.append(DeviceInfoRow(id: "last", label: "LAST RUN", value: status, tint: VColor.muted))
        }
        sections.append(DeviceInfoSection(id: "terminus", title: "Terminus", icon: "bolt.shield", rows: accessRows))

        return sections
    }

    @MainActor
    static func shareText(access: AccessModel, sections: [DeviceInfoSection]) -> String {
        var lines: [String] = []
        lines.append("Vesper \(AccessModel.appVersion) device report")
        for section in sections {
            lines.append("")
            lines.append("[\(section.title)]")
            for row in section.rows {
                lines.append("\(row.label): \(row.value)")
            }
        }
        lines.append("")
        lines.append("--- diagnostics ---")
        lines.append(access.diagnosticsText())
        return lines.joined(separator: "\n")
    }
}

@MainActor
final class DeviceInfoStore: ObservableObject {
    @Published private(set) var sections: [DeviceInfoSection] = []
    @Published private(set) var lastRefreshed: Date?
    @Published private(set) var shareText = ""

    private var scanGeneration = 0

    func refresh(access: AccessModel) {
        scanGeneration += 1
        let generation = scanGeneration
        let isReady = access.isReady
        DispatchQueue.global(qos: .userInitiated).async {
            let scan = DeviceInfoOps.scanDisks(includeLiveProbe: isReady)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scanGeneration == generation else { return }
                let snapshot = DeviceInfoOps.sections(access: access, scan: scan)
                self.sections = snapshot
                self.shareText = DeviceInfoOps.shareText(access: access, sections: snapshot)
                self.lastRefreshed = Date()
            }
        }
    }
}

struct DeviceInfoView: View {
    @EnvironmentObject private var access: AccessModel
    @EnvironmentObject private var info: DeviceInfoStore
    @State private var copied = false
    @State private var copyResetTask: Task<Void, Never>?
    @State private var priorBatteryMonitoring = false

    var body: some View {
        ZStack {
            VBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Device Info")
                        .font(.system(size: 28, weight: .semibold, design: .default))
                        .foregroundStyle(VColor.text)
                    ModHeaderText(text: "Read-only snapshot of this device, storage, battery/thermal state and Terminus diagnostics. Opening this screen never launches Terminus and never modifies a system file; when access is live, the live probe checks /private/var/mobile and ProvisioningProfiles with a temporary probe file that is immediately unlinked.")

                    ForEach(info.sections) { section in
                        VStack(alignment: .leading, spacing: 9) {
                            HStack(spacing: 9) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 9, style: .continuous).fill(VColor.raised)
                                    Image(systemName: section.icon)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(VColor.copper)
                                }
                                .frame(width: 30, height: 30)
                                Text(section.title)
                                    .font(.system(size: 16, weight: .semibold, design: .default))
                                    .foregroundStyle(VColor.text)
                            }
                            VStack(spacing: 8) {
                                ForEach(section.rows) { row in
                                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                                        Text(row.label)
                                            .font(.vsMono(9.5, weight: .semibold))
                                            .tracking(1.2)
                                            .foregroundStyle(VColor.muted)
                                            .frame(width: 82, alignment: .leading)
                                        Text(row.value)
                                            .font(.vsMono(11.5, weight: .medium))
                                            .foregroundStyle(row.tint)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                        Spacer(minLength: 0)
                                    }
                                }
                            }
                            .padding(13)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(VColor.panel))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(VColor.stroke, lineWidth: 1))
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            info.refresh(access: access)
                        } label: {
                            SecondaryLabel(icon: "arrow.clockwise", title: "Refresh")
                        }
                        .buttonStyle(PressStyle())

                        Button {
                            UIPasteboard.general.string = info.shareText
                            copied = true
                            copyResetTask?.cancel()
                            copyResetTask = Task {
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                guard !Task.isCancelled else { return }
                                copied = false
                            }
                        } label: {
                            SecondaryLabel(icon: copied ? "checkmark" : "doc.on.doc", title: copied ? "Copied" : "Copy report")
                        }
                        .buttonStyle(PressStyle())
                    }
                    ShareLink(item: info.shareText) {
                        SecondaryLabel(icon: "square.and.arrow.up", title: "Share report")
                    }
                    .buttonStyle(PressStyle())

                    if let refreshed = info.lastRefreshed {
                        Text("Updated \(refreshed.formatted(date: .omitted, time: .shortened))")
                            .font(.vsMono(9.5))
                            .foregroundStyle(VColor.muted.opacity(0.85))
                    }
                }
                .padding(.horizontal, VMetric.gutter)
                .padding(.top, 8)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("Device Info")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(VColor.ink, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onAppear {
            priorBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
            info.refresh(access: access)
        }
        .onDisappear {
            copyResetTask?.cancel()
            UIDevice.current.isBatteryMonitoringEnabled = priorBatteryMonitoring
        }
        .onChange(of: access.isReady) { _, _ in info.refresh(access: access) }
    }
}
