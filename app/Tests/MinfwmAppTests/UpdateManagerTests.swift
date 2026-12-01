import Foundation
import XCTest
@testable import MinfwmApp

private final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var recordedRequests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.recordedRequests.append(request)
        guard let handler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class UpdateManagerTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        suiteName = "UpdateManagerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
        MockURLProtocol.recordedRequests = []
        MockURLProtocol.requestHandler = nil
    }

    override func tearDown() {
        MockURLProtocol.recordedRequests = []
        MockURLProtocol.requestHandler = nil
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Version Comparison

    func testVersionComparisonNumericSegments() {
        XCTAssertTrue(UpdateManager.isVersion("v0.2", newerThan: "v0.1"))
        XCTAssertTrue(UpdateManager.isVersion("0.10", newerThan: "0.2"))
        XCTAssertTrue(UpdateManager.isVersion("1.0.0", newerThan: "0.9.9"))
        XCTAssertTrue(UpdateManager.isVersion("V2.1", newerThan: "2.0.9"))

        XCTAssertFalse(UpdateManager.isVersion("0.2", newerThan: "0.2.0"))
        XCTAssertFalse(UpdateManager.isVersion("v0.1", newerThan: "0.2"))
        XCTAssertEqual(UpdateManager.compareVersions("v1.2.0", "1.2"), .orderedSame)
    }

    func testVersionComparisonHandlesDevAndUnparseableSafely() {
        XCTAssertTrue(UpdateManager.isVersion("0.1", newerThan: "dev"))
        XCTAssertFalse(UpdateManager.isVersion("dev", newerThan: "0.1"))
        XCTAssertFalse(UpdateManager.isVersion("dev", newerThan: "dev"))
        XCTAssertFalse(UpdateManager.isVersion("v0.2-beta1", newerThan: "0.1"))
        XCTAssertFalse(UpdateManager.isVersion("", newerThan: "0.1"))
    }

    // MARK: - SHA256SUMS Parsing

    func testParseSHA256SumsStandardAndVariants() {
        let armHash = String(repeating: "a", count: 64)
        let intelHash = String(repeating: "B", count: 64)
        let text = """
        \(armHash)  minfWM-arm64.dmg
        \(intelHash) *./minfWM-x86_64.dmg
        invalid line
        """

        XCTAssertEqual(
            UpdateManager.parseSHA256Sums(text, forFileName: "minfWM-arm64.dmg"),
            armHash
        )
        XCTAssertEqual(
            UpdateManager.parseSHA256Sums(text, forFileName: "minfWM-x86_64.dmg"),
            intelHash.lowercased()
        )
        XCTAssertNil(UpdateManager.parseSHA256Sums(text, forFileName: "missing.dmg"))
    }

    // MARK: - Release Asset Selection

    func testParseReleaseResponseSelectsArchitectureAndOptionalChecksum() throws {
        let json = """
        {
          "tag_name": "v0.3",
          "body": "Bug fixes",
          "html_url": "https://github.com/snusxd/minfwm/releases/tag/v0.3",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "minfWM-arm64.dmg",
              "browser_download_url": "https://github.com/snusxd/minfwm/releases/download/v0.3/minfWM-arm64.dmg"
            },
            {
              "name": "minfWM-x86_64.dmg",
              "browser_download_url": "https://github.com/snusxd/minfwm/releases/download/v0.3/minfWM-x86_64.dmg"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/snusxd/minfwm/releases/download/v0.3/SHA256SUMS.txt"
            }
          ]
        }
        """.data(using: .utf8)!

        let armRelease = try XCTUnwrap(UpdateManager.parseReleaseResponse(data: json, architecture: .arm64))
        XCTAssertEqual(armRelease.version, "0.3")
        XCTAssertEqual(armRelease.tagName, "v0.3")
        XCTAssertEqual(armRelease.dmgName, "minfWM-arm64.dmg")
        XCTAssertEqual(armRelease.sha256URL?.lastPathComponent, "SHA256SUMS.txt")

        let intelRelease = try XCTUnwrap(UpdateManager.parseReleaseResponse(data: json, architecture: .x86_64))
        XCTAssertEqual(intelRelease.dmgName, "minfWM-x86_64.dmg")
    }

    func testParseReleaseResponseWithoutChecksumsStillSucceeds() throws {
        let json = """
        {
          "tag_name": "v0.1",
          "body": null,
          "html_url": "https://github.com/snusxd/minfwm/releases/tag/v0.1",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "minfWM-arm64.dmg",
              "browser_download_url": "https://github.com/snusxd/minfwm/releases/download/v0.1/minfWM-arm64.dmg"
            }
          ]
        }
        """.data(using: .utf8)!

        let release = try XCTUnwrap(UpdateManager.parseReleaseResponse(data: json, architecture: .arm64))
        XCTAssertNil(release.sha256URL)
        XCTAssertEqual(release.releaseNotes, "")
    }

    // MARK: - Self-Install Path Detection

    func testCanSelfInstallPathDetection() {
        XCTAssertTrue(
            UpdateManager.isSelfInstallableBundlePath(
                "/Applications/minfWM.app",
                isWritable: { _ in true },
                isOnReadOnlyVolume: { _ in false }
            )
        )

        XCTAssertFalse(
            UpdateManager.isSelfInstallableBundlePath(
                "/Users/test/code/minfwm/app/.build/debug/Minfwm",
                isWritable: { _ in true },
                isOnReadOnlyVolume: { _ in false }
            )
        )

        XCTAssertFalse(
            UpdateManager.isSelfInstallableBundlePath(
                "/private/var/folders/xx/T/AppTranslocation/UUID/d/minfWM.app",
                isWritable: { _ in true },
                isOnReadOnlyVolume: { _ in false }
            )
        )

        XCTAssertFalse(
            UpdateManager.isSelfInstallableBundlePath(
                "/Volumes/minfWM/minfWM.app",
                isWritable: { _ in true },
                isOnReadOnlyVolume: { _ in true }
            )
        )

        XCTAssertFalse(
            UpdateManager.isSelfInstallableBundlePath(
                "/Applications/minfWM.app",
                isWritable: { $0 == "/Applications/minfWM.app" },
                isOnReadOnlyVolume: { _ in false }
            )
        )
    }

    // MARK: - Network & ETag Behavior

    @MainActor
    func testAutoCheckDisabledMakesZeroNetworkRequestsOnLaunch() async {
        let manager = UpdateManager(defaults: defaults, session: session)
        manager.autoCheckEnabled = false

        MockURLProtocol.requestHandler = { _ in
            XCTFail("No network requests should be made when autoCheckEnabled is false")
            throw URLError(.cancelled)
        }

        manager.startAutomaticChecksIfEnabled()
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(MockURLProtocol.recordedRequests.isEmpty)
        XCTAssertEqual(manager.state, .idle)
    }

    @MainActor
    func testManualCheckWorksWhenAutoCheckDisabledAndUsesETag304() async {
        let manager = UpdateManager(
            defaults: defaults,
            session: session,
            presentConfirmation: { _ in false }
        )
        manager.autoCheckEnabled = false

        let releaseJSON = """
        {
          "tag_name": "v99.0",
          "body": "Major update",
          "html_url": "https://github.com/snusxd/minfwm/releases/tag/v99.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "\(UpdateManager.Architecture.current.dmgName)",
              "browser_download_url": "https://github.com/snusxd/minfwm/releases/download/v99.0/\(UpdateManager.Architecture.current.dmgName)"
            }
          ]
        }
        """.data(using: .utf8)!

        var callCount = 0
        MockURLProtocol.requestHandler = { request in
            callCount += 1
            if callCount == 1 {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["ETag": "\"abc123\""]
                )!
                return (response, releaseJSON)
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"abc123\"")
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 304,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (response, Data())
            }
        }

        await manager.performCheckForUpdates(userInitiated: true)
        guard case .available(let firstRelease) = manager.state else {
            return XCTFail("Expected .available state, got \(manager.state)")
        }
        XCTAssertEqual(firstRelease.version, "99.0")
        XCTAssertNotNil(manager.lastCheckedAt)

        await manager.performCheckForUpdates(userInitiated: true)
        guard case .available(let cachedRelease) = manager.state else {
            return XCTFail("Expected cached .available state on 304, got \(manager.state)")
        }
        XCTAssertEqual(cachedRelease, firstRelease)
    }

    @MainActor
    func testRateLimitResponseProducesClearError() async {
        let manager = UpdateManager(defaults: defaults, session: session)
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 403,
                httpVersion: nil,
                headerFields: ["X-RateLimit-Remaining": "0"]
            )!
            return (response, Data())
        }

        await manager.performCheckForUpdates(userInitiated: true)
        guard case .error(let message) = manager.state else {
            return XCTFail("Expected .error state, got \(manager.state)")
        }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("rate limit"))
    }

    // MARK: - Auto-Install Confirmation

    @MainActor
    func testAutoInstallEnabledDefaultsToFalseAndPersists() {
        let manager = UpdateManager(defaults: defaults, session: session)
        XCTAssertFalse(manager.autoInstallEnabled)

        manager.autoInstallEnabled = true
        let reloaded = UpdateManager(defaults: defaults, session: session)
        XCTAssertTrue(reloaded.autoInstallEnabled)
    }

    @MainActor
    func testAutomaticCheckWithAutoInstallEnabledPromptsOncePerVersion() async {
        var promptCount = 0
        let manager = UpdateManager(
            defaults: defaults,
            session: session,
            canSelfInstallOverride: true,
            presentConfirmation: { _ in
                promptCount += 1
                return false
            }
        )
        manager.autoInstallEnabled = true

        let releaseJSON = """
        {
          "tag_name": "v99.0",
          "body": "Major update",
          "html_url": "https://github.com/snusxd/minfwm/releases/tag/v99.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "\(UpdateManager.Architecture.current.dmgName)",
              "browser_download_url": "https://github.com/snusxd/minfwm/releases/download/v99.0/\(UpdateManager.Architecture.current.dmgName)"
            }
          ]
        }
        """.data(using: .utf8)!

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, releaseJSON)
        }

        await manager.performCheckForUpdates(userInitiated: false)
        XCTAssertEqual(promptCount, 1)
        if case .available(let release) = manager.state {
            XCTAssertEqual(release.version, "99.0")
        } else {
            XCTFail("Expected .available state after declining auto-install, got \(manager.state)")
        }

        // Subsequent automatic check for same version must not re-prompt in same session.
        await manager.performCheckForUpdates(userInitiated: false)
        XCTAssertEqual(promptCount, 1)
    }

    @MainActor
    func testAutomaticCheckWithAutoInstallDisabledDoesNotPrompt() async {
        var promptCount = 0
        let manager = UpdateManager(
            defaults: defaults,
            session: session,
            canSelfInstallOverride: true,
            presentConfirmation: { _ in
                promptCount += 1
                return false
            }
        )
        XCTAssertFalse(manager.autoInstallEnabled)

        let releaseJSON = """
        {
          "tag_name": "v99.0",
          "body": "Major update",
          "html_url": "https://github.com/snusxd/minfwm/releases/tag/v99.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "\(UpdateManager.Architecture.current.dmgName)",
              "browser_download_url": "https://github.com/snusxd/minfwm/releases/download/v99.0/\(UpdateManager.Architecture.current.dmgName)"
            }
          ]
        }
        """.data(using: .utf8)!

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, releaseJSON)
        }

        await manager.performCheckForUpdates(userInitiated: false)
        XCTAssertEqual(promptCount, 0)
    }

    @MainActor
    func testUserInitiatedCheckAlwaysTriggersConfirmationPromptEvenAfterLater() async {
        var promptCount = 0
        let manager = UpdateManager(
            defaults: defaults,
            session: session,
            canSelfInstallOverride: true,
            presentConfirmation: { _ in
                promptCount += 1
                return false
            }
        )
        manager.autoInstallEnabled = false

        let releaseJSON = """
        {
          "tag_name": "v99.0",
          "body": "Major update",
          "html_url": "https://github.com/snusxd/minfwm/releases/tag/v99.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "\(UpdateManager.Architecture.current.dmgName)",
              "browser_download_url": "https://github.com/snusxd/minfwm/releases/download/v99.0/\(UpdateManager.Architecture.current.dmgName)"
            }
          ]
        }
        """.data(using: .utf8)!

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, releaseJSON)
        }

        await manager.performCheckForUpdates(userInitiated: true)
        XCTAssertEqual(promptCount, 1)

        // User-initiated check must always prompt again even if declined previously.
        await manager.performCheckForUpdates(userInitiated: true)
        XCTAssertEqual(promptCount, 2)

        // Direct promptForUpdateConfirmation must also always prompt regardless of autoInstallEnabled or prior decline.
        if case .available(let release) = manager.state {
            manager.promptForUpdateConfirmation(release)
            XCTAssertEqual(promptCount, 3)
        } else {
            XCTFail("Expected .available state, got \(manager.state)")
        }
    }
}
