import AppKit
import CryptoKit
import Foundation
import Security

/// Why an update could not be installed. Every failure leaves the current app untouched.
enum AppUpdateError: LocalizedError {
    case unsignedBuild
    case noArchive
    case http(Int)
    case checksumMismatch
    case extractionFailed
    case noAppInArchive
    case signatureInvalid
    case wrongApp
    case notNewer
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsignedBuild:
            "This copy of Storage Pal isn't signed with a Developer ID, so it can't verify an update by itself. Download the new version from the release page instead."
        case .noArchive:
            "This release has no Storage Pal download attached. Open the release page to get it."
        case .http(let code):
            "The download failed (HTTP \(code)). Please try again later."
        case .checksumMismatch:
            "The downloaded update didn't match its published checksum, so it was discarded."
        case .extractionFailed:
            "The downloaded update couldn't be unpacked, so it was discarded."
        case .noAppInArchive:
            "The download didn't contain exactly one Storage Pal app, so it was discarded."
        case .signatureInvalid:
            "The update isn't signed by the same developer as this app, so it was discarded."
        case .wrongApp:
            "The download isn't Storage Pal, so it was discarded."
        case .notNewer:
            "The download isn't newer than the version you have, so nothing was changed."
        case .launchFailed(let detail):
            "The installer couldn't start (\(detail)). Your current version is unchanged."
        }
    }
}

@MainActor
final class AppUpdateService: ObservableObject {
    static let shared = AppUpdateService()

    @Published var status: UpdateCheckStatus = .idle
    @Published var isPresented: Bool = false

    @Published var lastCheckDate: Date? {
        didSet {
            UserDefaults.standard.set(lastCheckDate, forKey: "StoragePalLastUpdateCheckDate")
        }
    }

    @Published var automaticallyCheckForUpdates: Bool {
        didSet {
            UserDefaults.standard.set(automaticallyCheckForUpdates, forKey: "StoragePalAutoUpdateCheck")
        }
    }

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.23.0"
    }

    private let fm = FileManager.default
    private let releaseFeedURL = URL(string: "https://api.github.com/repos/richchips/storagepal/releases/latest")
    static let releasesPageURL = URL(string: "https://github.com/richchips/storagepal/releases/latest")

    init() {
        self.automaticallyCheckForUpdates = UserDefaults.standard.object(forKey: "StoragePalAutoUpdateCheck") as? Bool ?? true
        self.lastCheckDate = UserDefaults.standard.object(forKey: "StoragePalLastUpdateCheckDate") as? Date

        if automaticallyCheckForUpdates {
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await checkForUpdates(userInitiated: false)
            }
        }
    }

    // MARK: - Version Comparison

    nonisolated static func isVersion(_ v1: String, greaterThan v2: String) -> Bool {
        let clean1 = v1.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).components(separatedBy: ".")
        let clean2 = v2.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).components(separatedBy: ".")

        let maxCount = max(clean1.count, clean2.count)
        for i in 0..<maxCount {
            let num1 = i < clean1.count ? (Int(clean1[i]) ?? 0) : 0
            let num2 = i < clean2.count ? (Int(clean2[i]) ?? 0) : 0

            if num1 > num2 { return true }
            if num1 < num2 { return false }
        }
        return false
    }

    // MARK: - Check for Updates

    func checkForUpdates(userInitiated: Bool = false) async {
        if userInitiated {
            self.isPresented = true
        }
        status = .checking
        self.lastCheckDate = Date()

        guard let feedURL = releaseFeedURL else {
            status = .failed("Invalid release feed URL.")
            return
        }

        var request = URLRequest(url: feedURL)
        request.setValue("StoragePal/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 10

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                status = .failed("Invalid response from update server.")
                return
            }

            if httpResponse.statusCode == 200 {
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tagName = json["tag_name"] as? String else {
                    status = .failed("Could not parse release payload from GitHub.")
                    return
                }

                let remoteVersion = tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
                let body = json["body"] as? String ?? "Performance improvements, clinical de-identification upgrades, and single-auth batch cleaning."
                let publishedAt = (json["published_at"] as? String)?.prefix(10) ?? "Recently"

                let assets: [(name: String, url: String)] = (json["assets"] as? [[String: Any]] ?? []).compactMap { asset in
                    guard let name = asset["name"] as? String,
                          let url = asset["browser_download_url"] as? String else { return nil }
                    return (name: name, url: url)
                }
                let selection = Self.selectReleaseAssets(assets)

                let releaseInfo = AppReleaseInfo(
                    version: remoteVersion,
                    releaseDate: String(publishedAt),
                    releaseNotes: body,
                    downloadURL: selection.archive?.absoluteString ?? "",
                    sha256: nil,
                    minimumMacOSVersion: "14.0",
                    checksumURL: selection.checksum?.absoluteString
                )

                if Self.isVersion(remoteVersion, greaterThan: currentVersion) {
                    status = .updateAvailable(releaseInfo)
                    self.isPresented = true
                } else {
                    status = .upToDate(currentVersion: currentVersion)
                }
            } else if httpResponse.statusCode == 404 {
                status = .failed("No public release found for Storage Pal.")
            } else if httpResponse.statusCode == 403 {
                status = .failed("GitHub API rate limit exceeded or access forbidden.")
            } else {
                status = .failed("Update server returned HTTP status \(httpResponse.statusCode).")
            }
        } catch {
            status = .failed("Network error: \(error.localizedDescription)")
        }
    }

    // MARK: - Release Asset Selection

    /// Picks the app archive (a .zip whose name mentions Storage) and its "<archive>.sha256"
    /// companion. Only HTTPS links on GitHub's own hosts are accepted.
    nonisolated static func selectReleaseAssets(_ assets: [(name: String, url: String)]) -> (archive: URL?, checksum: URL?) {
        guard let archive = assets.first(where: {
            let name = $0.name.lowercased()
            return name.hasSuffix(".zip") && name.contains("storage")
        }), let archiveURL = trustedDownloadURL(archive.url) else {
            return (nil, nil)
        }
        let checksumName = archive.name + ".sha256"
        let checksumURL = assets.first(where: { $0.name == checksumName }).flatMap { trustedDownloadURL($0.url) }
        return (archiveURL, checksumURL)
    }

    nonisolated static func trustedDownloadURL(_ string: String) -> URL? {
        guard let url = URL(string: string), url.scheme == "https", let host = url.host?.lowercased() else { return nil }
        return (host == "github.com" || host.hasSuffix(".githubusercontent.com")) ? url : nil
    }

    func openReleasePage() {
        if let url = Self.releasesPageURL {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Verified Download and Staging

    /// Downloads, verifies and unpacks an update. Nothing is installed here; on any failure
    /// the download is discarded and the current app is untouched.
    func downloadAndInstallUpdate(release: AppReleaseInfo) async {
        do {
            let stagedApp = try await stageVerifiedUpdate(release: release)
            status = .readyToRelaunch(stagedURL: stagedApp)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    private func stageVerifiedUpdate(release: AppReleaseInfo) async throws -> URL {
        // Without a Developer ID signature there is no identity to check an update against,
        // so refuse before downloading anything.
        guard let teamID = Self.teamIdentifier(ofBundleAt: Bundle.main.bundleURL) else {
            throw AppUpdateError.unsignedBuild
        }
        guard let archiveURL = Self.trustedDownloadURL(release.downloadURL) else {
            throw AppUpdateError.noArchive
        }

        status = .downloading(progress: 0.1)
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("StoragePalUpdate_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let zipURL = stagingDir.appendingPathComponent("StoragePal.zip")

        do {
            let (downloadedURL, response) = try await URLSession.shared.download(from: archiveURL)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw AppUpdateError.http(http.statusCode)
            }
            try fm.moveItem(at: downloadedURL, to: zipURL)
            status = .downloading(progress: 0.6)

            if let checksumString = release.checksumURL, let checksumURL = Self.trustedDownloadURL(checksumString) {
                let (data, response) = try await URLSession.shared.data(from: checksumURL)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw AppUpdateError.http(http.statusCode)
                }
                guard let expected = Self.parseSHA256(from: String(decoding: data, as: UTF8.self)) else {
                    throw AppUpdateError.checksumMismatch
                }
                let actual = try await Task.detached(priority: .userInitiated) {
                    try AppUpdateService.sha256Hex(ofFileAt: zipURL)
                }.value
                guard actual == expected else { throw AppUpdateError.checksumMismatch }
            }
            status = .downloading(progress: 0.75)

            let extractDir = stagingDir.appendingPathComponent("Extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            let exitCode = try await Self.runTool("/usr/bin/ditto", ["-x", "-k", zipURL.path, extractDir.path])
            guard exitCode == 0 else { throw AppUpdateError.extractionFailed }

            let apps = ((try? fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "app" }
            guard apps.count == 1, let stagedApp = apps.first else { throw AppUpdateError.noAppInArchive }
            status = .downloading(progress: 0.9)

            try Self.verifyStagedApp(
                at: stagedApp,
                expectedTeamID: teamID,
                expectedBundleID: Bundle.main.bundleIdentifier,
                installedVersion: currentVersion
            )
            status = .downloading(progress: 1.0)
            return stagedApp
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    // MARK: - Verification Helpers

    nonisolated static func parseSHA256(from text: String) -> String? {
        // Accepts a bare hash or `shasum -a 256` output ("<hash>  Storage Pal.zip").
        guard let token = text.split(whereSeparator: { $0.isWhitespace }).first else { return nil }
        let hex = token.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        return hex
    }

    nonisolated static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func isValidTeamID(_ teamID: String) -> Bool {
        teamID.count == 10 && teamID.allSatisfy { ($0.isUppercase || $0.isNumber) && $0.isASCII }
    }

    /// The Apple Developer Team ID a bundle is signed with, or nil for unsigned/ad-hoc builds.
    nonisolated static func teamIdentifier(ofBundleAt url: URL) -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = (info as NSDictionary?) as? [String: Any],
              let teamID = dictionary[kSecCodeInfoTeamIdentifier as String] as? String,
              isValidTeamID(teamID) else { return nil }
        return teamID
    }

    /// Checks the staged app is validly signed by the same team, is Storage Pal, and is newer.
    nonisolated static func verifyStagedApp(
        at appURL: URL,
        expectedTeamID: String,
        expectedBundleID: String?,
        installedVersion: String
    ) throws {
        guard isValidTeamID(expectedTeamID) else { throw AppUpdateError.signatureInvalid }

        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(appURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else { throw AppUpdateError.signatureInvalid }

        var requirement: SecRequirement?
        let requirementText = "anchor apple generic and certificate leaf[subject.OU] = \"\(expectedTeamID)\""
        guard SecRequirementCreateWithString(requirementText as CFString, [], &requirement) == errSecSuccess,
              let teamRequirement = requirement else { throw AppUpdateError.signatureInvalid }

        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(code, flags, teamRequirement) == errSecSuccess else {
            throw AppUpdateError.signatureInvalid
        }

        guard let bundle = Bundle(url: appURL),
              let expectedBundleID,
              bundle.bundleIdentifier == expectedBundleID else { throw AppUpdateError.wrongApp }

        let stagedVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        guard isVersion(stagedVersion, greaterThan: installedVersion) else { throw AppUpdateError.notNewer }
    }

    nonisolated private static func runTool(_ path: String, _ arguments: [String]) async throws -> Int32 {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }.value
    }

    // MARK: - Safe Swap and Relaunch

    /// The installer script. Paths arrive as arguments (never pasted into the script), the
    /// current app is moved aside rather than deleted, and it is restored if the new copy
    /// fails to install or verify.
    nonisolated static let installerScript = """
    #!/bin/sh
    # Usage: install-update.sh <pid> <current.app> <staged.app> <staging-dir>
    PID="$1"; CURRENT="$2"; STAGED="$3"; STAGING="$4"
    echo "=== Storage Pal updater started $(date) ==="

    case "$CURRENT" in *.app) ;; *) echo "Unexpected app path; nothing changed."; exit 1 ;; esac
    if [ ! -d "$STAGED" ] || [ ! -d "$CURRENT" ]; then echo "Missing app bundle; nothing changed."; exit 1; fi

    # Wait up to 10 seconds for Storage Pal to quit. If it doesn't, leave everything as it is.
    WAITED=0
    while kill -0 "$PID" 2>/dev/null; do
        sleep 0.1
        WAITED=$((WAITED + 1))
        if [ "$WAITED" -ge 100 ]; then echo "App did not quit; update cancelled."; exit 1; fi
    done

    BACKUP="$(dirname "$CURRENT")/.StoragePal-previous-$$.app"
    if ! /bin/mv "$CURRENT" "$BACKUP"; then
        echo "Could not move the current app aside; update cancelled."
        /usr/bin/open "$CURRENT"
        exit 1
    fi

    if /usr/bin/ditto "$STAGED" "$CURRENT" && /usr/bin/codesign --verify --deep --strict "$CURRENT"; then
        /bin/rm -rf "$BACKUP"
        echo "Update installed."
    else
        echo "Install failed; restoring the previous version."
        /bin/rm -rf "$CURRENT"
        /bin/mv "$BACKUP" "$CURRENT"
    fi

    /usr/bin/open "$CURRENT"
    /bin/rm -rf "$STAGING"
    """

    func relaunchApp(stagedAppURL: URL) {
        let currentAppURL = Bundle.main.bundleURL
        let pid = ProcessInfo.processInfo.processIdentifier

        // Staged apps live at <temp>/StoragePalUpdate_<uuid>/Extracted/<name>.app
        var stagingDir = stagedAppURL.deletingLastPathComponent()
        if stagingDir.deletingLastPathComponent().lastPathComponent.hasPrefix("StoragePalUpdate_") {
            stagingDir = stagingDir.deletingLastPathComponent()
        }

        let scriptURL = fm.temporaryDirectory.appendingPathComponent("StoragePal-install-\(UUID().uuidString).sh")
        let logURL = fm.temporaryDirectory.appendingPathComponent("StoragePal-updater.log")

        do {
            try Self.installerScript.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
            if !fm.fileExists(atPath: logURL.path) {
                fm.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let logHandle = try FileHandle(forWritingTo: logURL)
            logHandle.seekToEndOfFile()

            // Detached so it survives this app quitting.
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
            task.arguments = ["/bin/sh", scriptURL.path, String(pid), currentAppURL.path, stagedAppURL.path, stagingDir.path]
            task.standardOutput = logHandle
            task.standardError = logHandle
            try task.run()
        } catch {
            status = .failed(AppUpdateError.launchFailed(error.localizedDescription).localizedDescription)
            return
        }

        // Quit so the installer can swap the bundle and relaunch.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            exit(0)
        }
    }
}
