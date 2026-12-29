import CryptoKit
import Foundation

// MARK: - Ed25519 verifier for the signed offsets profile

/// Called from offsets_profile.m through the C symbol lara_swift_ed25519_verify.
@_cdecl("lara_swift_ed25519_verify")
public func lara_swift_ed25519_verify(_ pub: UnsafePointer<UInt8>,
                                      _ msg: UnsafePointer<UInt8>,
                                      _ msgLen: Int,
                                      _ sig: UnsafePointer<UInt8>,
                                      _ sigLen: Int) -> Bool {
    guard sigLen == 64 else { return false }
    let keyData = Data(bytes: pub, count: 32)
    guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData) else { return false }
    let signature = Data(bytes: sig, count: sigLen)
    let message = Data(bytes: msg, count: msgLen)
    return key.isValidSignature(signature, for: message)
}

// MARK: - Non-isolated profile fetch / cache / verify core

/// Runs off the main actor. Talks to offsets_profile.m/offsets.m, which own
/// all applied offset globals; keeping every apply on one serial queue keeps
/// those globals consistent with the UI state.
enum RemoteProfileCore {
    static let primaryBase = "https://lara-f2-profiles.pages.dev/v1"
    static let fallbackBase = "https://lara-f2.pages.dev/v1"
    private static let cacheMetaVersion = 2

    struct CachePaths {
        let profile: URL
        let etag: URL
        let source: URL
        let meta: URL
        let negative: URL
    }

    struct CacheMeta {
        let appTag: String
        let fetchedAt: TimeInterval
        let ttl: TimeInterval
        let version: Int

        func expired(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
            now >= fetchedAt + ttl
        }
    }

    struct FetchResult {
        let status: Int
        let data: Data?
        let etag: String?
        let error: String
    }

    struct UpdateResult {
        let ok: Bool
        let status: String
    }

    struct RefreshOutcome {
        let networkOK: Bool
        let status: String
        let applied: Bool
        let applyError: String
    }

    static func applyCached() -> (applied: Bool, error: String) {
        var err = [CChar](repeating: 0, count: 256)
        let ok = err.withUnsafeMutableBufferPointer { buffer in
            vesper_remote_profile_apply(buffer.baseAddress, buffer.count)
        }
        return (ok, cString(err))
    }

    static func refresh(machine: String, build: String, cachePath: String, appTag: String) -> RefreshOutcome {
        let paths = cachePaths(profilePath: cachePath, machine: machine, build: build)
        let fm = FileManager.default
        // Manual refresh always clears a negative-cache marker first.
        try? fm.removeItem(at: paths.negative)
        let result = runUpdate(machine: machine, build: build, paths: paths, appTag: appTag,
                               timeout: 8, forceUnconditional: false)
        if !result.ok, result.status.hasPrefix("not-found") {
            writeMeta(CacheMeta(appTag: appTag,
                                fetchedAt: Date().timeIntervalSince1970,
                                ttl: 900,
                                version: cacheMetaVersion), to: paths.negative)
        }
        let applied = applyCached()
        return RefreshOutcome(networkOK: result.ok,
                              status: result.status,
                              applied: applied.applied,
                              applyError: applied.error)
    }

    static func cachePaths(profilePath: String, machine: String, build: String) -> CachePaths {
        let profile = URL(fileURLWithPath: profilePath)
        let dir = profile.deletingLastPathComponent()
        return CachePaths(
            profile: profile,
            etag: dir.appendingPathComponent("\(machine)-\(build).etag"),
            source: dir.appendingPathComponent("\(machine)-\(build).source"),
            meta: dir.appendingPathComponent("\(machine)-\(build).meta"),
            negative: dir.appendingPathComponent("\(machine)-\(build).negative")
        )
    }

    static func cString(_ buffer: [CChar]) -> String {
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func cString(_ pointer: UnsafePointer<CChar>?) -> String {
        guard let pointer else { return "" }
        return String(cString: pointer)
    }

    private static func readMeta(_ url: URL) -> CacheMeta? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var values: [String: String] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        guard let app = values["app"],
              let fetched = Double(values["fetched"] ?? ""),
              let ttl = Double(values["ttl"] ?? ""),
              fetched > 0, ttl > 0 else { return nil }
        let version = Int(values["v"] ?? "") ?? 0
        return CacheMeta(appTag: app, fetchedAt: fetched, ttl: ttl, version: version)
    }

    private static func writeMeta(_ meta: CacheMeta, to url: URL) {
        let text = String(format: "v=%d\napp=%@\nfetched=%.0f\nttl=%.0f\n",
                          meta.version, meta.appTag, meta.fetchedAt, meta.ttl)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func profileTTL() -> TimeInterval {
        // 48h +/- 12h, matching lara's profile refresh cadence.
        return TimeInterval(Int.random(in: 36...60) * 3600)
    }

    private static func verifySigned(_ data: Data, machine: String, build: String, apply: Bool) -> (Bool, String) {
        var err = [CChar](repeating: 0, count: 256)
        let ok: Bool = data.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self).baseAddress
            return err.withUnsafeMutableBufferPointer { buffer in
                machine.withCString { m in
                    build.withCString { b in
                        lara_profile_verify_signed_bytes(ptr, raw.count, m, b, apply,
                                                         buffer.baseAddress, buffer.count)
                    }
                }
            }
        }
        return (ok, cString(err))
    }

    private static func verifyCached(machine: String, build: String) -> (Bool, String) {
        var err = [CChar](repeating: 0, count: 256)
        let ok: Bool = err.withUnsafeMutableBufferPointer { buffer in
            machine.withCString { m in
                build.withCString { b in
                    lara_profile_load_cached_signed(m, b, false, buffer.baseAddress, buffer.count)
                }
            }
        }
        return (ok, cString(err))
    }

    private static func encodedPathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func profileURLs(machine: String, build: String) -> [String] {
        let m = encodedPathSegment(machine)
        let b = encodedPathSegment(build)
        return [primaryBase, fallbackBase].map { "\($0)/profile/\(m)/\(b).json" }
    }

    private static func fetchOnce(urlString: String, etag: String?, timeout: TimeInterval, appTag: String) -> FetchResult {
        guard let url = URL(string: urlString) else {
            return FetchResult(status: 0, data: nil, etag: nil, error: "bad-url")
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        // This updater owns TTL/cache decisions and ETag revalidation; never
        // let the system URLCache answer on its own.
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 7
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpAdditionalHeaders = ["User-Agent": "Vesper/\(appTag) (lara-f2 profile client)"]
        let session = URLSession(configuration: config)

        let semaphore = DispatchSemaphore(value: 0)
        var result = FetchResult(status: 0, data: nil, etag: nil, error: "no-response")
        let task = session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                result = FetchResult(status: 0, data: nil, etag: nil, error: error.localizedDescription)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                result = FetchResult(status: 0, data: nil, etag: nil, error: "not-http")
                return
            }
            result = FetchResult(status: http.statusCode,
                                 data: data,
                                 etag: http.value(forHTTPHeaderField: "ETag"),
                                 error: "")
        }
        task.resume()
        if semaphore.wait(timeout: .now() + timeout + 2) == .timedOut {
            task.cancel()
            session.invalidateAndCancel()
            return FetchResult(status: 0, data: nil, etag: nil, error: "timeout")
        }
        session.finishTasksAndInvalidate()
        return result
    }

    private static func runUpdate(machine: String, build: String, paths: CachePaths,
                                  appTag: String, timeout: TimeInterval,
                                  forceUnconditional: Bool) -> UpdateResult {
        let fm = FileManager.default
        var cachedEtag = ""
        // Only send If-None-Match when the matching cached body exists. A 304
        // without a local body must never count as a cache hit.
        if !forceUnconditional,
           fm.fileExists(atPath: paths.profile.path),
           let saved = try? String(contentsOf: paths.etag, encoding: .utf8) {
            cachedEtag = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let urls = profileURLs(machine: machine, build: build)
        var lastErr = "no-url"
        var saw404 = false
        var only404 = true

        for url in urls {
            var etag = cachedEtag
            var result = fetchOnce(urlString: url, etag: etag, timeout: timeout, appTag: appTag)
            if result.status == 304 {
                let cached = verifyCached(machine: machine, build: build)
                if cached.0 {
                    writeMeta(CacheMeta(appTag: appTag,
                                        fetchedAt: Date().timeIntervalSince1970,
                                        ttl: profileTTL(),
                                        version: cacheMetaVersion), to: paths.meta)
                    try? fm.removeItem(at: paths.negative)
                    return UpdateResult(ok: true, status: "etag-hit")
                }
                // Stale ETag: drop it and unconditionally refetch once.
                try? fm.removeItem(at: paths.etag)
                etag = ""
                result = fetchOnce(urlString: url, etag: nil, timeout: timeout, appTag: appTag)
                if result.status == 304 {
                    lastErr = "304-after-unconditional"
                    only404 = false
                    continue
                }
            }
            if result.status == 404 {
                lastErr = "http-404"
                saw404 = true
                continue
            }
            if result.status != 200 {
                let detail = result.error.isEmpty ? "http-\(result.status)" : result.error
                lastErr = detail
                only404 = false
                continue
            }
            guard let body = result.data, !body.isEmpty else {
                lastErr = "empty-body"
                only404 = false
                continue
            }
            let verified = verifySigned(body, machine: machine, build: build, apply: false)
            if !verified.0 {
                lastErr = "reject:\(verified.1)"
                only404 = false
                continue
            }
            do {
                try fm.createDirectory(at: paths.profile.deletingLastPathComponent(),
                                       withIntermediateDirectories: true)
                try body.write(to: paths.profile, options: .atomic)
                try (result.etag ?? "").write(to: paths.etag, atomically: true, encoding: .utf8)
                try url.write(to: paths.source, atomically: true, encoding: .utf8)
                writeMeta(CacheMeta(appTag: appTag,
                                    fetchedAt: Date().timeIntervalSince1970,
                                    ttl: profileTTL(),
                                    version: cacheMetaVersion), to: paths.meta)
                try? fm.removeItem(at: paths.negative)
            } catch {
                lastErr = "cache-write-failed"
                only404 = false
                continue
            }
            let cached = verifyCached(machine: machine, build: build)
            if cached.0 {
                return UpdateResult(ok: true, status: "accepted")
            }
            lastErr = "cache-verify-failed:\(cached.1)"
            only404 = false
        }
        if saw404 && only404 {
            return UpdateResult(ok: false, status: "not-found:http-404")
        }
        return UpdateResult(ok: false, status: "no-profile:\(lastErr)")
    }
}

// MARK: - Observable profile store

@MainActor
final class RemoteProfileStore: ObservableObject {
    @Published private(set) var isApplied = false
    @Published private(set) var isBusy = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var machine = ""
    @Published private(set) var build = ""
    @Published private(set) var kernelUUID = ""
    @Published private(set) var pubkeyFingerprint = ""
    @Published private(set) var profileSource = ""
    @Published private(set) var cachePath = ""
    @Published private(set) var cachePresent = false
    @Published private(set) var cacheModified: Date?
    @Published private(set) var statusLine = "Signed profile not loaded."
    @Published private(set) var lastError: String?
    @Published private(set) var lastRefreshSummary: String?

    private nonisolated static let applyQueue = DispatchQueue(label: "com.totallynotasterxyz.vesper.remote-profile",
                                                             qos: .userInitiated)

    init() {
        let m = RemoteProfileCore.cString(lara_profile_current_machine())
        let b = RemoteProfileCore.cString(lara_profile_current_build())
        let u = RemoteProfileCore.cString(lara_profile_current_kernel_uuid())
        let fpr = RemoteProfileCore.cString(lara_profile_pubkey_fpr())
        let path: String = m.withCString { mp in
            b.withCString { bp in
                RemoteProfileCore.cString(lara_profile_cached_path(mp, bp))
            }
        }
        machine = m
        build = b
        kernelUUID = u
        pubkeyFingerprint = fpr
        cachePath = path
        cachePresent = !path.isEmpty && FileManager.default.fileExists(atPath: path)
    }

    var identityLine: String {
        "\(machine) · \(build)"
    }

    var stateLabel: String {
        if isApplied { return "Verified · applied" }
        if isBusy { return "Loading…" }
        return "Not applied"
    }

    var sourceLabel: String {
        let parts = [profileSource.isEmpty ? "Signed profile (Ed25519)" : profileSource,
                     "key \(pubkeyFingerprint.isEmpty ? "?" : pubkeyFingerprint)"]
        return parts.joined(separator: " · ")
    }

    var cacheLabel: String {
        guard cachePresent else { return "No cached file" }
        return "Present · \(URL(fileURLWithPath: cachePath).lastPathComponent)"
    }

    var appTag: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(version)(\(build))"
    }

    /// Startup path: cached signed profile only, never network.
    func reloadCachedProfile() {
        guard !hasLoaded, !isBusy else { return }
        hasLoaded = true
        isBusy = true
        isRefreshing = false
        statusLine = "Loading cached signed profile…"
        lastError = nil
        let path = cachePath
        let fm = FileManager.default
        Self.applyQueue.async {
            let applied = RemoteProfileCore.applyCached()
            let present = fm.fileExists(atPath: path)
            let attrs = try? fm.attributesOfItem(atPath: path)
            let modified = attrs?[.modificationDate] as? Date
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.cachePresent = present
                self.cacheModified = modified
                self.finishApply(applied: applied.applied, error: applied.error,
                                 context: "cached", networkOK: true, networkStatus: "")
            }
        }
    }

    /// Manual Refresh: fetches the signed profile, verifies it before touching
    /// the cache, then re-applies it. Never allowed while RemoteCall is active.
    func refresh(blockedBy controller: RemoteCallController? = nil) {
        guard !isBusy else { return }
        if let controller, controller.blocksProfileRefresh {
            statusLine = "Disconnect RemoteCall before refreshing offsets."
            return
        }
        guard !machine.isEmpty, !build.isEmpty, !cachePath.isEmpty else {
            lastError = "Cannot determine this device's machine/build for the profile fetch."
            return
        }
        isBusy = true
        isRefreshing = true
        lastError = nil
        lastRefreshSummary = nil
        statusLine = "Fetching signed profile from lara-f2…"
        let machine = machine
        let build = build
        let path = cachePath
        let tag = appTag
        let fm = FileManager.default
        Self.applyQueue.async {
            let outcome = RemoteProfileCore.refresh(machine: machine, build: build,
                                                    cachePath: path, appTag: tag)
            let present = fm.fileExists(atPath: path)
            let attrs = try? fm.attributesOfItem(atPath: path)
            let modified = attrs?[.modificationDate] as? Date
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.isRefreshing = false
                self.cachePresent = present
                self.cacheModified = modified
                self.finishApply(applied: outcome.applied, error: outcome.applyError,
                                 context: "manual", networkOK: outcome.networkOK,
                                 networkStatus: outcome.status)
            }
        }
    }

    private func finishApply(applied: Bool, error: String, context: String,
                             networkOK: Bool, networkStatus: String) {
        isApplied = applied
        if applied {
            let source = RemoteProfileCore.cString(lara_profile_selected_source())
            profileSource = source.isEmpty ? "cached-signed" : source
        } else {
            profileSource = ""
        }

        if context == "cached" {
            if applied {
                statusLine = "Signed profile loaded from cache."
                lastError = nil
            } else {
                statusLine = "No verified signed profile is cached for \(identityLine)."
                lastError = Self.describeApplyError(error, machine: machine, build: build)
            }
            return
        }

        if applied && networkOK {
            statusLine = "Signed profile verified and applied."
            lastError = nil
            lastRefreshSummary = "Updated (\(networkStatus))"
        } else if applied {
            statusLine = "Refresh failed; using the cached signed profile."
            lastError = "Profile refresh failed: \(networkStatus). The existing verified cache is still active."
            lastRefreshSummary = "Offline cache kept (\(networkStatus))"
        } else {
            statusLine = "Signed profile refresh failed."
            lastRefreshSummary = "No valid profile (\(networkStatus))"
            let detail = Self.describeApplyError(error, machine: machine, build: build)
            if networkOK {
                lastError = "Profile fetched but rejected: \(detail)"
            } else {
                lastError = "\(networkStatus) · \(detail)"
            }
        }
    }

    private static func describeApplyError(_ error: String, machine: String, build: String) -> String {
        if error.isEmpty || error == "no-cache" {
            return "No cached signed profile for \(machine)/\(build). Tap Refresh while online."
        }
        if error.contains("no-cache") {
            return "No valid cached signed profile for \(machine)/\(build) (\(error))."
        }
        return "Profile rejected: \(error)"
    }
}
