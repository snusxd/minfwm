import AppKit
import CryptoKit
import Foundation

@MainActor
final class UpdateManager: ObservableObject {
    struct ReleaseInfo: Equatable, Codable {
        let version: String
        let tagName: String
        let releaseNotes: String
        let htmlURL: URL
        let dmgURL: URL
        let dmgName: String
        let sha256URL: URL?
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(ReleaseInfo)
        case downloading(progress: Double)
        case installing
        case error(String)
    }

    enum Architecture: String {
        case arm64
        case x86_64

        static var current: Architecture {
            #if arch(arm64)
            return .arm64
            #else
            return .x86_64
            #endif
        }

        var dmgName: String {
            "minfWM-\(rawValue).dmg"
        }
    }

    @Published private(set) var state: State = .idle
    @Published var autoCheckEnabled: Bool {
        didSet {
            defaults.set(autoCheckEnabled, forKey: Keys.autoCheckEnabled)
            if autoCheckEnabled {
                if hasStartedAutomaticChecks {
                    schedulePeriodicTimer()
                }
            } else {
                periodicTimer?.invalidate()
                periodicTimer = nil
            }
        }
    }
    @Published var autoInstallEnabled: Bool {
        didSet {
            defaults.set(autoInstallEnabled, forKey: Keys.autoInstallEnabled)
        }
    }
    @Published private(set) var lastCheckedAt: Date?

    var onBeforeInstall: (@MainActor () -> Void)?

    private enum Keys {
        static let autoCheckEnabled = "updater.autoCheckEnabled"
        static let autoInstallEnabled = "updater.autoInstallEnabled"
        static let lastCheckedAt = "updater.lastCheckedAt"
        static let cachedETag = "updater.cachedETag"
        static let cachedRelease = "updater.cachedRelease"
    }

    private static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/snusxd/minfwm/releases/latest")!
    private static let latestReleasePageURL = URL(string: "https://github.com/snusxd/minfwm/releases/latest")!
    private static let checkInterval: TimeInterval = 24 * 60 * 60
    private static let expectedBundleIdentifier = "com.minfwm.app"

    private let defaults: UserDefaults
    private let session: URLSession
    private let bundle: Bundle
    private let canSelfInstallOverride: Bool?
    private let presentConfirmation: (@MainActor (ReleaseInfo) -> Bool)?
    private var periodicTimer: Timer?
    private var hasStartedAutomaticChecks = false
    private var promptedVersion: String?

    init(
        defaults: UserDefaults = .standard,
        session: URLSession = .shared,
        bundle: Bundle = .main,
        canSelfInstallOverride: Bool? = nil,
        presentConfirmation: (@MainActor (ReleaseInfo) -> Bool)? = nil,
        onBeforeInstall: (@MainActor () -> Void)? = nil
    ) {
        self.defaults = defaults
        self.session = session
        self.bundle = bundle
        self.canSelfInstallOverride = canSelfInstallOverride
        self.presentConfirmation = presentConfirmation
        self.onBeforeInstall = onBeforeInstall

        if defaults.object(forKey: Keys.autoCheckEnabled) == nil {
            self.autoCheckEnabled = true
        } else {
            self.autoCheckEnabled = defaults.bool(forKey: Keys.autoCheckEnabled)
        }
        self.autoInstallEnabled = defaults.bool(forKey: Keys.autoInstallEnabled)
        self.lastCheckedAt = defaults.object(forKey: Keys.lastCheckedAt) as? Date
    }

    deinit {
        periodicTimer?.invalidate()
    }

    var currentVersion: String {
        if let short = bundle.infoDictionary?["CFBundleShortVersionString"] as? String {
            let trimmed = short.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return "dev"
    }

    var canSelfInstall: Bool {
        if let canSelfInstallOverride {
            return canSelfInstallOverride
        }
        return Self.isSelfInstallableBundlePath(
            bundle.bundleURL.path,
            isWritable: { FileManager.default.isWritableFile(atPath: $0) },
            isOnReadOnlyVolume: { path in
                let url = URL(fileURLWithPath: path)
                let values = try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey])
                return values?.volumeIsReadOnly == true
            }
        )
    }

    func startAutomaticChecksIfEnabled() {
        hasStartedAutomaticChecks = true
        guard autoCheckEnabled else {
            periodicTimer?.invalidate()
            periodicTimer = nil
            return
        }

        schedulePeriodicTimer()

        let shouldCheckNow: Bool
        if let lastCheckedAt {
            shouldCheckNow = Date().timeIntervalSince(lastCheckedAt) >= Self.checkInterval
        } else {
            shouldCheckNow = true
        }

        if shouldCheckNow {
            Task {
                await performCheckForUpdates(userInitiated: false)
            }
        }
    }

    func checkForUpdates(userInitiated: Bool) {
        Task {
            await performCheckForUpdates(userInitiated: userInitiated)
        }
    }

    func installUpdate() {
        guard case .available(let release) = state else {
            return
        }
        guard canSelfInstall else {
            state = .error("Automatic installation is unavailable from this location. Please download the release from GitHub.")
            return
        }

        Task {
            await performInstallUpdate(release: release)
        }
    }

    func openReleasePage() {
        if case .available(let release) = state {
            NSWorkspace.shared.open(release.htmlURL)
        } else if let cached = loadCachedRelease() {
            NSWorkspace.shared.open(cached.htmlURL)
        } else {
            NSWorkspace.shared.open(Self.latestReleasePageURL)
        }
    }

    // MARK: - Update Check

    private func schedulePeriodicTimer() {
        periodicTimer?.invalidate()
        periodicTimer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.autoCheckEnabled else { return }
                await self.performCheckForUpdates(userInitiated: false)
            }
        }
    }

    func performCheckForUpdates(userInitiated: Bool) async {
        switch state {
        case .checking, .downloading, .installing:
            return
        default:
            break
        }

        state = .checking

        var request = URLRequest(url: Self.latestReleaseAPIURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("minfWM/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let etag = defaults.string(forKey: Keys.cachedETag), !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                state = .error("Invalid server response while checking for updates.")
                return
            }

            if http.statusCode == 304 {
                recordCheckTimestamp()
                if let cached = loadCachedRelease(), Self.isVersion(cached.version, newerThan: currentVersion) {
                    state = .available(cached)
                    promptAutoInstallIfNeeded(for: cached, userInitiated: userInitiated)
                } else {
                    state = .upToDate
                }
                return
            }

            guard http.statusCode == 200 else {
                state = .error(Self.httpErrorMessage(statusCode: http.statusCode, headers: http.allHeaderFields))
                return
            }

            recordCheckTimestamp()
            if let etag = Self.headerValue("ETag", in: http.allHeaderFields) {
                defaults.set(etag, forKey: Keys.cachedETag)
            }

            guard let release = try Self.parseReleaseResponse(data: data, architecture: .current) else {
                state = .error("No compatible release asset found for \(Architecture.current.rawValue).")
                return
            }

            saveCachedRelease(release)

            if Self.isVersion(release.version, newerThan: currentVersion) {
                state = .available(release)
                promptAutoInstallIfNeeded(for: release, userInitiated: userInitiated)
            } else {
                state = .upToDate
            }
        } catch {
            if userInitiated || !isCancellationError(error) {
                state = .error("Update check failed: \(error.localizedDescription)")
            } else {
                state = .idle
            }
        }
    }

    private func recordCheckTimestamp() {
        let now = Date()
        lastCheckedAt = now
        defaults.set(now, forKey: Keys.lastCheckedAt)
    }

    private func loadCachedRelease() -> ReleaseInfo? {
        guard let data = defaults.data(forKey: Keys.cachedRelease) else {
            return nil
        }
        return try? JSONDecoder().decode(ReleaseInfo.self, from: data)
    }

    private func saveCachedRelease(_ release: ReleaseInfo) {
        if let data = try? JSONEncoder().encode(release) {
            defaults.set(data, forKey: Keys.cachedRelease)
        }
    }

    private func isCancellationError(_ error: Error) -> Bool {
        (error as NSError).domain == NSURLErrorDomain && (error as NSError).code == NSURLErrorCancelled
    }

    private func promptAutoInstallIfNeeded(for release: ReleaseInfo, userInitiated: Bool) {
        if userInitiated {
            promptForUpdateConfirmation(release)
            return
        }

        guard autoInstallEnabled,
              canSelfInstall,
              promptedVersion != release.version else {
            return
        }

        promptedVersion = release.version
        promptForUpdateConfirmation(release)
    }

    func promptForUpdateConfirmation(_ release: ReleaseInfo) {
        let confirmed: Bool
        if let presentConfirmation {
            confirmed = presentConfirmation(release)
        } else {
            confirmed = defaultPresentConfirmation(for: release)
        }

        guard confirmed else {
            return
        }

        if canSelfInstall {
            installUpdate()
        } else {
            openReleasePage()
        }
    }

    private func defaultPresentConfirmation(for release: ReleaseInfo) -> Bool {
        NSApplication.shared.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Update Available"
        if canSelfInstall {
            alert.informativeText = "minfWM \(release.version) is available (you have \(currentVersion)). Do you want to download, install, and restart now?"
            alert.addButton(withTitle: "Install & Restart")
        } else {
            alert.informativeText = "minfWM \(release.version) is available (you have \(currentVersion)). Automatic installation is unavailable from this location. Do you want to download the release from GitHub?"
            alert.addButton(withTitle: "Download Release")
        }
        alert.addButton(withTitle: "Later")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Download & Install

    private func performInstallUpdate(release: ReleaseInfo) async {
        let fileManager = FileManager.default
        let workDir = fileManager.temporaryDirectory.appendingPathComponent("minfwm-update-\(UUID().uuidString)", isDirectory: true)
        let dmgPath = workDir.appendingPathComponent(release.dmgName)
        let mountPoint = workDir.appendingPathComponent("mount", isDirectory: true)
        let stagedDir = workDir.appendingPathComponent("staged", isDirectory: true)
        let stagedApp = stagedDir.appendingPathComponent("minfWM.app", isDirectory: true)
        var didMountDMG = false
        var keepWorkDirForHelper = false

        func cleanup(detachIfNeeded: Bool) async {
            if detachIfNeeded {
                _ = await Self.detachDMG(at: mountPoint)
            }
            if !keepWorkDirForHelper {
                try? fileManager.removeItem(at: workDir)
            }
        }

        do {
            try fileManager.createDirectory(at: workDir, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: stagedDir, withIntermediateDirectories: true)

            state = .downloading(progress: 0.0)
            let computedSHA256 = try await downloadFileWithSHA256(from: release.dmgURL, to: dmgPath) { [weak self] progress in
                self?.state = .downloading(progress: progress)
            }

            if let sha256URL = release.sha256URL {
                var sumRequest = URLRequest(url: sha256URL)
                sumRequest.setValue("minfWM/\(currentVersion)", forHTTPHeaderField: "User-Agent")
                let (sumData, sumResponse) = try await session.data(for: sumRequest)
                guard let http = sumResponse as? HTTPURLResponse, http.statusCode == 200 else {
                    state = .error("Failed to download SHA256SUMS.txt for verification.")
                    await cleanup(detachIfNeeded: false)
                    return
                }
                guard let sumText = String(data: sumData, encoding: .utf8),
                      let expectedHash = Self.parseSHA256Sums(sumText, forFileName: release.dmgName) else {
                    state = .error("Missing checksum entry for \(release.dmgName) in SHA256SUMS.txt.")
                    await cleanup(detachIfNeeded: false)
                    return
                }
                guard expectedHash.caseInsensitiveCompare(computedSHA256) == .orderedSame else {
                    state = .error("Checksum verification failed for \(release.dmgName).")
                    await cleanup(detachIfNeeded: false)
                    return
                }
            }

            state = .installing

            let attachResult = try await Self.runProcess(
                "/usr/bin/hdiutil",
                arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, dmgPath.path]
            )
            guard attachResult.status == 0 else {
                state = .error("Failed to mount update disk image.")
                await cleanup(detachIfNeeded: false)
                return
            }
            didMountDMG = true

            guard let sourceApp = Self.findAppBundle(in: mountPoint) else {
                state = .error("Updated minfWM.app was not found inside the disk image.")
                await cleanup(detachIfNeeded: didMountDMG)
                return
            }

            let copyResult = try await Self.runProcess("/usr/bin/ditto", arguments: [sourceApp.path, stagedApp.path])
            guard copyResult.status == 0 else {
                state = .error("Failed to stage updated application.")
                await cleanup(detachIfNeeded: didMountDMG)
                return
            }

            _ = await Self.detachDMG(at: mountPoint)
            didMountDMG = false

            guard Self.validateBundleIdentifier(at: stagedApp, expected: Self.expectedBundleIdentifier) else {
                state = .error("Update verification failed: unexpected bundle identifier.")
                await cleanup(detachIfNeeded: false)
                return
            }

            let codesignResult = try await Self.runProcess(
                "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", stagedApp.path]
            )
            guard codesignResult.status == 0 else {
                state = .error("Update code signature verification failed.")
                await cleanup(detachIfNeeded: false)
                return
            }

            _ = try? await Self.runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", stagedApp.path])

            // Stop embedded minfwm service/daemon cleanly before swapping bundles.
            onBeforeInstall?()
            await Self.stopEmbeddedServiceProcesses()

            let targetApp = bundle.bundleURL
            let helperScriptURL = workDir.appendingPathComponent("install.sh")
            try Self.writeInstallScript(to: helperScriptURL)

            let pid = String(ProcessInfo.processInfo.processIdentifier)
            let launcher = Process()
            launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
            launcher.arguments = [helperScriptURL.path, pid, targetApp.path, stagedApp.path, workDir.path]
            launcher.standardInput = FileHandle.nullDevice
            launcher.standardOutput = FileHandle.nullDevice
            launcher.standardError = FileHandle.nullDevice
            try launcher.run()

            keepWorkDirForHelper = true
            NSApplication.shared.terminate(nil)
        } catch {
            await cleanup(detachIfNeeded: didMountDMG)
            state = .error("Update installation failed: \(error.localizedDescription)")
        }
    }

    private func downloadFileWithSHA256(
        from url: URL,
        to destination: URL,
        onProgress: @MainActor (Double) -> Void
    ) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue("minfWM/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(
                domain: "UpdateManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to download update archive."]
            )
        }

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let expectedLength = response.expectedContentLength
        var receivedLength: Int64 = 0
        var hasher = SHA256()
        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var lastReportedProgress = -1.0

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer)
                hasher.update(data: buffer)
                receivedLength += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)

                if expectedLength > 0 {
                    let progress = min(1.0, max(0.0, Double(receivedLength) / Double(expectedLength)))
                    if progress - lastReportedProgress >= 0.01 {
                        lastReportedProgress = progress
                        onProgress(progress)
                    }
                }
            }
        }

        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            hasher.update(data: buffer)
            receivedLength += Int64(buffer.count)
        }

        onProgress(1.0)
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Pure Testable Helpers

    nonisolated static func normalizeVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    nonisolated static func parseVersionSegments(_ raw: String) -> [Int]? {
        let normalized = normalizeVersion(raw)
        guard !normalized.isEmpty else { return nil }
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }

        var segments: [Int] = []
        segments.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = Int(part) else {
                return nil
            }
            segments.append(value)
        }
        return segments
    }

    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let leftSegments = parseVersionSegments(lhs)
        let rightSegments = parseVersionSegments(rhs)

        switch (leftSegments, rightSegments) {
        case (nil, nil):
            return .orderedSame
        case (nil, .some):
            return .orderedAscending
        case (.some, nil):
            return .orderedDescending
        case (.some(let l), .some(let r)):
            let count = max(l.count, r.count)
            for index in 0..<count {
                let lv = index < l.count ? l[index] : 0
                let rv = index < r.count ? r[index] : 0
                if lv < rv { return .orderedAscending }
                if lv > rv { return .orderedDescending }
            }
            return .orderedSame
        }
    }

    nonisolated static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        guard parseVersionSegments(candidate) != nil else {
            return false
        }
        return compareVersions(candidate, current) == .orderedDescending
    }

    nonisolated static func parseSHA256Sums(_ contents: String, forFileName fileName: String) -> String? {
        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            guard let firstSpace = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
                continue
            }
            let hashPart = String(line[..<firstSpace]).lowercased()
            guard hashPart.count == 64, hashPart.allSatisfy({ $0.isHexDigit }) else {
                continue
            }

            var namePart = String(line[firstSpace...]).trimmingCharacters(in: .whitespaces)
            if namePart.hasPrefix("*") {
                namePart.removeFirst()
            }
            if namePart.hasPrefix("./") {
                namePart = String(namePart.dropFirst(2))
            }

            let baseName = URL(fileURLWithPath: namePart).lastPathComponent
            if namePart == fileName || baseName == fileName {
                return hashPart
            }
        }
        return nil
    }

    nonisolated static func parseReleaseResponse(data: Data, architecture: Architecture = .current) throws -> ReleaseInfo? {
        let payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        guard !payload.draft, !payload.prerelease else {
            return nil
        }

        let targetDMG = architecture.dmgName
        guard let dmgAsset = payload.assets.first(where: { $0.name == targetDMG }) else {
            return nil
        }

        let shaAsset = payload.assets.first(where: { $0.name == "SHA256SUMS.txt" })
        return ReleaseInfo(
            version: normalizeVersion(payload.tagName),
            tagName: payload.tagName,
            releaseNotes: payload.body ?? "",
            htmlURL: payload.htmlURL,
            dmgURL: dmgAsset.browserDownloadURL,
            dmgName: dmgAsset.name,
            sha256URL: shaAsset?.browserDownloadURL
        )
    }

    nonisolated static func isSelfInstallableBundlePath(
        _ path: String,
        isWritable: (String) -> Bool,
        isOnReadOnlyVolume: (String) -> Bool
    ) -> Bool {
        guard !path.isEmpty else { return false }
        let url = URL(fileURLWithPath: path)
        guard url.pathExtension == "app" else { return false }
        guard !path.contains("/AppTranslocation/") else { return false }
        guard !isOnReadOnlyVolume(path) else { return false }

        let parentPath = url.deletingLastPathComponent().path
        return isWritable(path) && isWritable(parentPath)
    }

    // MARK: - Private System Helpers

    private struct GitHubReleasePayload: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: URL

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }

        let tagName: String
        let body: String?
        let htmlURL: URL
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case body
            case htmlURL = "html_url"
            case draft
            case prerelease
            case assets
        }
    }

    private static func headerValue(_ name: String, in headers: [AnyHashable: Any]) -> String? {
        for (key, value) in headers {
            if let keyStr = key as? String, keyStr.caseInsensitiveCompare(name) == .orderedSame {
                return value as? String
            }
        }
        return nil
    }

    private static func httpErrorMessage(statusCode: Int, headers: [AnyHashable: Any]) -> String {
        if (statusCode == 403 || statusCode == 429),
           headerValue("X-RateLimit-Remaining", in: headers) == "0" {
            return "GitHub API rate limit exceeded. Try again later or download from GitHub."
        }
        if statusCode == 404 {
            return "No published releases found on GitHub."
        }
        return "GitHub returned HTTP \(statusCode) while checking for updates."
    }

    private static func findAppBundle(in mountPoint: URL) -> URL? {
        let preferred = mountPoint.appendingPathComponent("minfWM.app", isDirectory: true)
        if FileManager.default.fileExists(atPath: preferred.path) {
            return preferred
        }
        let items = (try? FileManager.default.contentsOfDirectory(
            at: mountPoint,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        return items.first { $0.pathExtension == "app" }
    }

    private static func validateBundleIdentifier(at appURL: URL, expected: String) -> Bool {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String else {
            return false
        }
        return bundleID == expected
    }

    private nonisolated static func detachDMG(at mountPoint: URL) async -> Bool {
        if let result = try? await runProcess("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path]),
           result.status == 0 {
            return true
        }
        if let forced = try? await runProcess("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-force"]),
           forced.status == 0 {
            return true
        }
        return false
    }

    private nonisolated static func stopEmbeddedServiceProcesses() async {
        _ = try? await runProcess("/usr/bin/pkill", arguments: ["-TERM", "-f", "minfwm (service|daemon)"])
        for _ in 0..<20 {
            let check = try? await runProcess("/usr/bin/pgrep", arguments: ["-f", "minfwm (service|daemon)"])
            if check?.status != 0 {
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        _ = try? await runProcess("/usr/bin/pkill", arguments: ["-KILL", "-f", "minfwm (service|daemon)"])
    }

    private static func writeInstallScript(to url: URL) throws {
        let script = """
        #!/bin/sh
        set -u
        PID="$1"
        TARGET="$2"
        STAGED="$3"
        WORKDIR="$4"
        BACKUP="${TARGET}.old"

        i=0
        while [ "$i" -lt 150 ]; do
          if ! kill -0 "$PID" 2>/dev/null; then
            break
          fi
          sleep 0.1
          i=$((i + 1))
        done

        rm -rf "$BACKUP"
        if [ -e "$TARGET" ]; then
          if ! mv "$TARGET" "$BACKUP"; then
            rm -rf "$WORKDIR"
            exit 1
          fi
        fi

        if ! mv "$STAGED" "$TARGET"; then
          if [ -e "$BACKUP" ]; then
            mv "$BACKUP" "$TARGET" || true
          fi
          rm -rf "$WORKDIR"
          exit 1
        fi

        rm -rf "$BACKUP" "$WORKDIR"
        /usr/bin/open -n "$TARGET"
        """
        try script.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private nonisolated static func runProcess(
        _ executablePath: String,
        arguments: [String]
    ) async throws -> (status: Int32, output: String) {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executablePath)
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            process.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""
            return (process.terminationStatus, output)
        }.value
    }
}
