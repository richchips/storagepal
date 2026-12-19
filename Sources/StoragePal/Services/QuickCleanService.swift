import Foundation

actor QuickCleanService {
    public static let shared = QuickCleanService()

    private let browserCleaner = BrowserCleanerService()
    private let logCleaner = SystemLogCleanerService()
    private let devScanner = DeveloperScanner()
    private let orphanedService = OrphanedResidueService()
    private let fm = FileManager.default
    private let home = FileManager.default.homeDirectoryForCurrentUser

    public init() {}

    /// Performs a high-speed parallel scan across all low-risk, disposable clutter locations.
    public func scanQuickCleanTargets(progress: (@Sendable (String) async -> Void)? = nil) async -> QuickCleanScanResult {
        var items: [QuickCleanItem] = []

        await progress?("Scanning disposable browser caches…")
        let browserGroups = await browserCleaner.scanBrowserCaches()
        for group in browserGroups {
            items.append(
                QuickCleanItem(
                    id: "browser-\(group.id)",
                    name: "\(group.browser.rawValue) Web Cache",
                    url: group.cacheURL,
                    bytes: group.bytes,
                    category: .browserCaches,
                    detail: "\(group.fileCount) cached files & media buffers",
                    isSafeByDefault: true
                )
            )
        }

        if Task.isCancelled { return QuickCleanScanResult(items: items) }

        await progress?("Scanning stale diagnostic & crash logs…")
        let logGroups = await logCleaner.scanStaleLogs(olderThanDays: 14)
        for group in logGroups {
            items.append(
                QuickCleanItem(
                    id: "log-\(group.id)",
                    name: group.name,
                    url: group.url,
                    bytes: group.bytes,
                    category: .systemLogs,
                    detail: "\(group.fileCount) stale crash/diagnostic files (>14 days)",
                    isSafeByDefault: true
                )
            )
        }

        if Task.isCancelled { return QuickCleanScanResult(items: items) }

        await progress?("Scanning developer & build caches…")
        let devResult = await devScanner.scan()
        for candidate in devResult.xcodeCandidates {
            items.append(
                QuickCleanItem(
                    id: "xcode-\(candidate.id)",
                    name: candidate.name,
                    url: candidate.url,
                    bytes: candidate.bytes,
                    category: .developerCaches,
                    detail: "Xcode DerivedData & temporary build files",
                    isSafeByDefault: true
                )
            )
        }

        for candidate in devResult.installerCandidates {
            items.append(
                QuickCleanItem(
                    id: "installer-\(candidate.id)",
                    name: candidate.name,
                    url: candidate.url,
                    bytes: candidate.bytes,
                    category: .orphanedInstallers,
                    detail: "Installer already present in /Applications",
                    isSafeByDefault: true
                )
            )
        }

        for candidate in devResult.projectArtifactCandidates {
            items.append(
                QuickCleanItem(
                    id: "project-\(candidate.id)",
                    name: candidate.name,
                    url: candidate.url,
                    bytes: candidate.bytes,
                    category: .staleProjectArtifacts,
                    detail: "Untouched dependency / build directory (>30 days)",
                    isSafeByDefault: false
                )
            )
        }

        for candidate in devResult.creativeCacheCandidates {
            items.append(
                QuickCleanItem(
                    id: "creative-\(candidate.id)",
                    name: candidate.name,
                    url: candidate.url,
                    bytes: candidate.bytes,
                    category: .developerCaches,
                    detail: "Creative app scratch & media cache",
                    isSafeByDefault: true
                )
            )
        }

        if Task.isCancelled { return QuickCleanScanResult(items: items) }

        await progress?("Checking orphaned app leftovers…")
        let residues = await orphanedService.scanOrphanedResidues()
        for residue in residues {
            items.append(
                QuickCleanItem(
                    id: "residue-\(residue.id)",
                    name: residue.name,
                    url: residue.url,
                    bytes: residue.bytes,
                    category: .orphanedResidue,
                    detail: "No installed app appears to use this \(residue.category) folder. Review before removing.",
                    isSafeByDefault: false
                )
            )
        }

        // The user's Trash is deliberately not offered here. Emptying it is permanent,
        // and Storage Pal never deletes anything permanently on the user's behalf.

        return QuickCleanScanResult(createdAt: Date(), items: items)
    }

    /// Executes safe cleanup of selected quick clean items.
    public func executeQuickClean(items: [QuickCleanItem]) async -> QuickCleanSummary {
        var totalReclaimed: Int64 = 0
        var cleanedCount = 0
        var failedCount = 0
        var categoryBreakdown: [QuickCleanCategoryKind: Int64] = [:]

        // 1. Clean browser caches
        let browserItems = items.filter { $0.category == .browserCaches }
        if !browserItems.isEmpty {
            // Only clean the browser caches the user actually left ticked.
            let selectedCachePaths = Set(browserItems.map { $0.url.path })
            let browserGroups = await browserCleaner.scanBrowserCaches()
            for group in browserGroups where selectedCachePaths.contains(group.cacheURL.path) {
                let groupReclaimed = await browserCleaner.cleanCache(for: group)
                if groupReclaimed > 0 {
                    totalReclaimed += groupReclaimed
                    cleanedCount += group.fileCount
                    categoryBreakdown[.browserCaches, default: 0] += groupReclaimed
                }
            }
        }

        // 2. Clean stale logs
        let logItems = items.filter { $0.category == .systemLogs }
        for item in logItems {
            let group = SystemLogGroup(
                name: item.name,
                category: "Diagnostics",
                url: item.url,
                bytes: item.bytes,
                fileCount: 1,
                oldestFileDate: nil
            )
            let reclaimed = await logCleaner.cleanStaleLogs(in: group, olderThanDays: 14)
            if reclaimed > 0 {
                totalReclaimed += reclaimed
                cleanedCount += 1
                categoryBreakdown[.systemLogs, default: 0] += reclaimed
            }
        }

        // 3. Clean files/directories using FileTrashService
        let trashCandidates = items.filter {
            $0.category != .browserCaches && $0.category != .systemLogs && $0.category != .userTrash
        }

        if !trashCandidates.isEmpty {
            let batch = trashCandidates.map { (url: $0.url, name: $0.name, bytes: $0.bytes, category: $0.category.rawValue) }
            let summary = await MainActor.run {
                // No administrator escalation from a one-click clean: anything macOS
                // protects is reported back for the user to handle deliberately.
                FileTrashService.shared.trashBatch(items: batch, allowAdminElevation: false)
            }
            totalReclaimed += summary.reclaimedBytes
            cleanedCount += summary.successCount
            failedCount += summary.failedItems.count

            for item in trashCandidates {
                if summary.successfulItems.contains(where: { $0.url.path == item.url.path }) {
                    categoryBreakdown[item.category, default: 0] += item.bytes
                }
            }
        }

        return QuickCleanSummary(
            reclaimedBytes: totalReclaimed,
            cleanedItemsCount: cleanedCount,
            categoryBreakdown: categoryBreakdown,
            failedCount: failedCount
        )
    }
}
