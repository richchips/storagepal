import CryptoKit
import Foundation
import PDFKit

@MainActor
final class AITokenSwapService: ObservableObject {
    static let shared = AITokenSwapService()

    @Published private(set) var activeSessions: [TokenSwapSession] = []

    private let fm = FileManager.default
    private let home = FileManager.default.homeDirectoryForCurrentUser

    /// Sessions map stand-in tokens back to real names and identifiers, so they are only
    /// ever written to disk encrypted (AES-GCM-256, key kept in the login Keychain).
    private let keyStore = KeychainKeyStore(
        service: "com.storagepal.mac.tokensessions.key",
        account: "StoragePalTokenSessionKey"
    )
    private var sessionKey: SymmetricKey?
    private static let encryptedExtension = "session"
    private static let legacyPlaintextExtension = "json"

    private var sessionsDirectory: URL {
        let dir = home.appendingPathComponent("Library/Application Support/com.storagepal.mac/TokenSessions")
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    init() {
        loadSessions()
    }

    // MARK: - Forward Pass (Token Creation)

    func createSession(
        documentName: String,
        template: RedactionTemplateKind,
        matches: [SensitiveEntityMatch]
    ) -> TokenSwapSession {
        var tokenMap: [String: String] = [:]
        var realToTokenMap: [String: String] = [:]

        for match in matches where match.isEnabled {
            tokenMap[match.tokenReplacement] = match.originalText
            realToTokenMap[match.originalText] = match.tokenReplacement
        }

        let session = TokenSwapSession(
            id: UUID().uuidString,
            documentName: documentName,
            template: template.rawValue,
            createdAt: Date(),
            tokenMap: tokenMap,
            realToTokenMap: realToTokenMap
        )

        activeSessions.insert(session, at: 0)
        saveSession(session)
        return session
    }

    // MARK: - Reverse Pass (Restoration from AI)

    func restoreRealData(aiResponseText: String, session: TokenSwapSession) -> (restoredText: String, replacementsCount: Int) {
        var result = aiResponseText
        var count = 0

        // Sort tokens by length descending to prevent partial match collisions
        let sortedTokens = session.tokenMap.keys.sorted { $0.count > $1.count }

        for token in sortedTokens {
            guard let realValue = session.tokenMap[token] else { continue }
            if result.contains(token) {
                result = result.replacingOccurrences(of: token, with: realValue)
                count += 1
            }
        }

        return (result, count)
    }

    func restorePDF(aiPDFURL: URL, session: TokenSwapSession, targetURL: URL) throws -> Int {
        guard let pdf = PDFDocument(url: aiPDFURL) else {
            throw NSError(domain: "AITokenSwapService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to open PDF."])
        }

        var replacements = 0
        let sortedTokens = session.tokenMap.keys.sorted { $0.count > $1.count }

        for token in sortedTokens {
            guard let realValue = session.tokenMap[token] else { continue }
            let selections = pdf.findString(token, withOptions: .caseInsensitive)
            for selection in selections {
                guard let page = selection.pages.first else { continue }
                let bounds = selection.bounds(for: page)

                // Render replacement text over token region
                let annotation = PDFAnnotation(bounds: bounds, forType: .freeText, withProperties: nil)
                annotation.contents = realValue
                annotation.font = NSFont.systemFont(ofSize: 9, weight: .semibold)
                annotation.fontColor = .systemGreen
                annotation.color = .white
                page.addAnnotation(annotation)
                replacements += 1
            }
        }

        guard pdf.write(to: targetURL) else {
            throw NSError(domain: "AITokenSwapService", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to save restored PDF."])
        }

        return replacements
    }

    // MARK: - Session Storage

    func deleteSession(id: String) {
        for ext in [Self.encryptedExtension, Self.legacyPlaintextExtension] {
            try? fm.removeItem(at: sessionsDirectory.appendingPathComponent("\(id).\(ext)"))
        }
        activeSessions.removeAll { $0.id == id }
    }

    private func sessionFiles(withExtension ext: String) -> [URL] {
        let files = (try? fm.contentsOfDirectory(at: sessionsDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == ext }
    }

    /// Returns the session key, creating one only if no encrypted sessions exist yet.
    private func resolveSessionKey() -> SymmetricKey? {
        if let sessionKey { return sessionKey }
        let hasEncryptedSessions = !sessionFiles(withExtension: Self.encryptedExtension).isEmpty
        switch keyStore.loadOrCreateKey(hasExistingCiphertext: hasEncryptedSessions) {
        case .success(let key):
            sessionKey = key
            return key
        case .failure(let error):
            AppErrorLogService.shared.log(
                category: "AITokenSwap",
                message: "Token session key unavailable; sessions kept in memory only",
                details: error.localizedDescription
            )
            return nil
        }
    }

    @discardableResult
    private func saveSession(_ session: TokenSwapSession) -> Bool {
        // Without the key the session lives in memory only: real data is never written in the clear.
        guard let key = resolveSessionKey(),
              let json = try? JSONEncoder().encode(session),
              let sealed = try? AES.GCM.seal(json, using: key).combined else { return false }

        let file = sessionsDirectory.appendingPathComponent("\(session.id).\(Self.encryptedExtension)")
        do {
            try sealed.write(to: file, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch {
            return false
        }
    }

    private func loadSessions() {
        let encryptedFiles = sessionFiles(withExtension: Self.encryptedExtension)
        let legacyFiles = sessionFiles(withExtension: Self.legacyPlaintextExtension)
        // Don't touch the Keychain at all until there is something to read.
        guard !encryptedFiles.isEmpty || !legacyFiles.isEmpty else { return }

        var loaded: [TokenSwapSession] = []
        let thirtyDaysAgo = Date().addingTimeInterval(-30 * 86400)
        let key = resolveSessionKey()

        if let key {
            for file in encryptedFiles {
                guard let data = try? Data(contentsOf: file),
                      let box = try? AES.GCM.SealedBox(combined: data),
                      let json = try? AES.GCM.open(box, using: key),
                      let session = try? JSONDecoder().decode(TokenSwapSession.self, from: json) else { continue }
                if session.createdAt < thirtyDaysAgo {
                    try? fm.removeItem(at: file)
                } else {
                    loaded.append(session)
                }
            }
        }

        // Sessions saved by earlier versions were plain JSON. Re-save them encrypted, then
        // remove the plaintext copy (only once the encrypted copy is safely written).
        for file in legacyFiles {
            guard let data = try? Data(contentsOf: file),
                  let session = try? JSONDecoder().decode(TokenSwapSession.self, from: data) else { continue }
            if session.createdAt < thirtyDaysAgo {
                try? fm.removeItem(at: file)
                continue
            }
            if !loaded.contains(where: { $0.id == session.id }) {
                loaded.append(session)
            }
            if key != nil, saveSession(session) {
                try? fm.removeItem(at: file)
            }
        }

        self.activeSessions = loaded.sorted { $0.createdAt > $1.createdAt }
    }
}
