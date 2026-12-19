import Foundation

/// Finds ~/Library folders that no installed app appears to use.
///
/// This is a heuristic, so it is deliberately conservative: when in doubt, a folder is
/// *not* reported. A wrong "leftover" can be an iPhone backup or a mailbox, so missing a
/// real leftover costs far less than flagging something that is still in use.
actor OrphanedResidueService {
    private let fm = FileManager.default
    private let home = FileManager.default.homeDirectoryForCurrentUser

    /// Folders modified more recently than this are assumed to still be in use.
    static let recentActivityWindow: TimeInterval = 30 * 24 * 60 * 60

    struct InstalledApps: Sendable {
        /// Lowercased app names (file name, CFBundleName, CFBundleDisplayName).
        var names: Set<String> = []
        /// Lowercased bundle identifiers.
        var bundleIDs: Set<String> = []
    }

    /// Prefixes owned by macOS or by vendors whose shared data must never be guessed at.
    static let reservedPrefixes: [String] = [
        "com.apple.", "apple", "system.", "org.swift.", "com.google.keystone", "group.com.apple."
    ]

    /// Exact folder names (lowercased) that belong to macOS or hold irreplaceable data.
    static let reservedNames: Set<String> = [
        // macOS and iCloud system data
        "system", "clouddocs", "mobile documents", "quicklook", "automator", "safari", "finder",
        "dock", "preferences", "keychains", "accounts", "addressbook", "callhistorydb",
        "callhistorytransactions", "messages", "mail", "photos", "passes", "reminders",
        "calendar", "notes", "contextstoresubsystem", "suggestions", "coredata", "crashreporter",
        "identityservices", "feedbackassistant", "assistant", "spotlight", "bluetooth", "audio",
        "fontcollections", "fonts", "colorpickers", "colorsync", "services", "sounds",
        "screen savers", "preferencepanes", "input methods", "keyboard layouts", "voicetrigger",
        "biome", "knowledge", "metadata", "containers", "application support", "group containers",
        "caches", "logs", "saved application state", "webkit", "byhost",
        // Irreplaceable user data that no app in /Applications "owns"
        "mobilesync",          // iPhone and iPad backups
        "fileprovider",        // iCloud Drive / Dropbox / OneDrive sync state
        "icloud", "cloudkit", "diskimages", "syncservices", "animoji", "networkserviceproxy",
        "google", "microsoft", "adobe"
    ]

    init() {}

    /// Scans for residual support folders left behind by previously uninstalled apps.
    func scanOrphanedResidues() async -> [OrphanedAppResidue] {
        let installed = await gatherInstalledApps()
        let recentCutoff = Date().addingTimeInterval(-Self.recentActivityWindow)

        let searchLocations: [(category: String, path: String)] = [
            ("Application Support", "Library/Application Support"),
            ("Containers", "Library/Containers"),
            ("Group Containers", "Library/Group Containers"),
            ("Caches", "Library/Caches"),
            ("Preferences", "Library/Preferences"),
            ("Saved Application State", "Library/Saved Application State")
        ]

        var residues: [OrphanedAppResidue] = []

        for (category, relPath) in searchLocations {
            if Task.isCancelled { break }
            let baseDir = home.appendingPathComponent(relPath)
            guard fm.fileExists(atPath: baseDir.path) else { continue }

            guard let entries = try? fm.contentsOfDirectory(
                at: baseDir,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for itemURL in entries {
                if Task.isCancelled { break }
                let itemName = itemURL.lastPathComponent

                guard Self.isProbablyOrphaned(folderName: itemName, installed: installed) else { continue }

                let values = try? itemURL.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey])
                if values?.isSymbolicLink == true { continue }
                // Something wrote here recently, so something still uses it.
                if let modified = values?.contentModificationDate, modified > recentCutoff { continue }

                let sz = measureSize(itemURL)
                // Only include orphaned folders that actually occupy space (> 100 KB)
                guard sz >= 100_000 else { continue }

                residues.append(
                    OrphanedAppResidue(
                        name: formatDisplayName(for: itemName),
                        bundleIdentifier: itemName.contains(".") ? itemName : nil,
                        category: category,
                        url: itemURL,
                        bytes: sz,
                        lastModified: values?.contentModificationDate
                    )
                )
            }
        }

        return residues.sorted { $0.bytes > $1.bytes }
    }

    // MARK: - Matching (pure, unit-tested)

    /// Returns true only when the folder is attributable to an app *and* no installed app
    /// matches it. Anything reserved, unattributable or ambiguous returns false.
    nonisolated static func isProbablyOrphaned(folderName: String, installed: InstalledApps) -> Bool {
        var name = folderName
        for suffix in [".plist", ".savedState", ".binarycookies"] where name.lowercased().hasSuffix(suffix.lowercased()) {
            name = String(name.dropLast(suffix.count))
        }

        // Group containers are often prefixed with a 10-character Apple Team ID,
        // e.g. "UBF8T346G9.Office" (Microsoft Office's shared data, including Outlook mail).
        var hadTeamPrefix = false
        if let dot = name.firstIndex(of: "."),
           name.distance(from: name.startIndex, to: dot) == 10,
           name[..<dot].allSatisfy({ ($0.isUppercase || $0.isNumber) && $0.isASCII }) {
            name = String(name[name.index(after: dot)...])
            hadTeamPrefix = true
        }

        var lower = name.lowercased()
        if isReserved(lower) || folderName.lowercased().contains("com.apple.") { return false }

        if lower.hasPrefix("group.") { lower = String(lower.dropFirst(6)) }
        if lower.hasPrefix("groups.") { lower = String(lower.dropFirst(7)) }
        if isReserved(lower) { return false }

        let components = lower.split(separator: ".").map(String.init)
        let isReverseDNS = components.count >= 2

        // A team-ID container we can't tie to a bundle identifier is unattributable.
        if hadTeamPrefix && !isReverseDNS { return false }

        return !isMatchedToInstalledApp(lower, components: components, installed: installed)
    }

    nonisolated static func isReserved(_ lowerName: String) -> Bool {
        if reservedNames.contains(lowerName) { return true }
        if reservedPrefixes.contains(where: { lowerName.hasPrefix($0) }) { return true }
        // macOS daemons keep state in all-lowercase folders ending in "d" (routined, icdd, homed…).
        if !lowerName.contains("."), !lowerName.contains(" "), lowerName.count >= 4,
           lowerName.hasSuffix("d"), lowerName.allSatisfy({ $0.isLowercase && $0.isASCII }) {
            return true
        }
        return false
    }

    nonisolated private static func isMatchedToInstalledApp(
        _ lower: String,
        components: [String],
        installed: InstalledApps
    ) -> Bool {
        let squashed = lower.replacingOccurrences(of: " ", with: "")

        if installed.bundleIDs.contains(lower) || installed.names.contains(lower) { return true }

        for name in installed.names where name.count >= 4 {
            let squashedName = name.replacingOccurrences(of: " ", with: "")
            if lower.contains(name) || squashed.contains(squashedName) { return true }
            // "Adobe" ↔ "Adobe Photoshop 2025", "Steam" ↔ "Steam"
            if lower.count >= 4, name.contains(lower) { return true }
        }

        for bid in installed.bundleIDs where bid.count >= 6 {
            if lower.contains(bid) || bid.contains(lower) { return true }
        }

        if components.count >= 2 {
            // Same vendor as an installed app (e.g. com.docker.* while Docker is installed).
            let vendor = components.prefix(2).joined(separator: ".") + "."
            if installed.bundleIDs.contains(where: { $0.hasPrefix(vendor) }) { return true }
        } else if lower.count >= 4 {
            // Plain folder names that match part of a bundle ID: "steam" ↔ com.valvesoftware.steam,
            // "setapp" ↔ com.setapp.DesktopClient.
            let genericParts: Set<String> = ["com", "org", "net", "app", "mac", "macos", "desktop", "client", "helper"]
            for bid in installed.bundleIDs {
                let parts = bid.split(separator: ".").dropFirst().map(String.init)
                if parts.contains(where: { !genericParts.contains($0) && ($0 == lower || $0 == squashed) }) { return true }
            }
        }

        return false
    }

    // MARK: - Installed app discovery

    private func gatherInstalledApps() async -> InstalledApps {
        var installed = InstalledApps()

        // Searched recursively: Adobe, Setapp, Microsoft and others install apps in subfolders.
        let appRoots: [(url: URL, maxDepth: Int)] = [
            (URL(fileURLWithPath: "/Applications"), 4),
            (URL(fileURLWithPath: "/System/Applications"), 2),
            (home.appendingPathComponent("Applications"), 4)
        ]

        for (root, maxDepth) in appRoots where fm.fileExists(atPath: root.path) {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in true }
            ) else { continue }

            while let item = enumerator.nextObject() as? URL {
                if Task.isCancelled { return installed }
                if enumerator.level > maxDepth {
                    enumerator.skipDescendants()
                    continue
                }
                guard item.pathExtension.lowercased() == "app" else { continue }
                enumerator.skipDescendants()

                installed.names.insert(item.deletingPathExtension().lastPathComponent.lowercased())
                let plistURL = item.appendingPathComponent("Contents/Info.plist")
                if let data = try? Data(contentsOf: plistURL),
                   let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                    if let bid = plist["CFBundleIdentifier"] as? String { installed.bundleIDs.insert(bid.lowercased()) }
                    for key in ["CFBundleName", "CFBundleDisplayName"] {
                        if let value = plist[key] as? String, !value.isEmpty { installed.names.insert(value.lowercased()) }
                    }
                }
            }
        }

        return installed
    }

    // MARK: - Private Helpers

    private func formatDisplayName(for rawName: String) -> String {
        var cleaned = rawName
        if cleaned.hasSuffix(".savedState") {
            cleaned = String(cleaned.dropLast(11))
        }
        // Extract meaningful stem from reverse domain notation (e.g. com.tinyspeck.slackmacgap -> Slack)
        if cleaned.contains(".") {
            let parts = cleaned.split(separator: ".")
            if let last = parts.last, last.count > 2 {
                return String(last).capitalized
            }
        }
        return cleaned
    }

    private func measureSize(_ url: URL) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileSizeKey]))?.totalFileAllocatedSize ?? 0)
        }

        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey],
            options: [.skipsHiddenFiles],
            errorHandler: nil
        ) else { return 0 }

        var total: Int64 = 0
        while let fileURL = enumerator.nextObject() as? URL {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }
}
