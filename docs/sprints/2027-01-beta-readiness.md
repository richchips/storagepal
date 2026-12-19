## Sprint Plan: Beta Readiness (Sprint 1)
**Dates:** Mon 4 Jan 2027 to Fri 15 Jan 2027 | **Team:** 1 developer (with AI coding agents)
**Sprint Goal:** Put a notarized, review-first Storage Pal beta in testers' hands that never loses data and makes no claim it can't prove.

> **Assumptions to correct:** one developer, two weeks, about 5 focused hours a day, no PTO. Change the capacity table if any of that is wrong.

### Carryover (from branch `claude/sharp-pascal-oxl7uo`)
The beta blockers are fixed in code but **not yet compiled or run on a Mac**. Verifying them is the first item below.

| Done on branch | Needs on a Mac |
|---|---|
| Quick Clean is trash-only, never empties Trash, no admin prompts, leftovers start unticked | `swift build`, `swift test`, manual QA |
| Conservative orphan detection (iPhone backups, Office/Outlook, Apple containers protected) | Run a scan on a real Mac; check nothing important is flagged |
| Trash fallback no longer widens permissions; admin moves never overwrite | Trash a locked file and a root-owned file |
| Vault never regenerates its key; token-swap sessions encrypted | Unlock an existing vault; confirm old sessions migrate |
| Updater verifies Developer ID team and checksum, rolls back on failure | Needs a Developer ID build (P0-3) to test end to end |

### Capacity
| Person | Available Days | Allocation | Notes |
|--------|---------------|------------|-------|
| Developer | 10 of 10 | 50 hours | About 5 focused hours a day |
| **Total** | **10** | **50 hours** | Planned to about 70% for interruptions and Apple review waits |

### Sprint Backlog
| Priority | Item | Estimate | Owner | Dependencies |
|----------|------|----------|-------|--------------|
| P0-1 | **Verify the blocker branch on a Mac.** Run `swift build` and `swift test`, fix any compile errors, run the QA checklist below, then merge. | 4 h | Dev | None |
| P0-2 | **macOS CI.** GitHub Actions `macos-14` job running `swift build` and `swift test` on every PR. Mark the network test (`testAppUpdateServiceStatusFlow`) and the tests that touch the real home folder so CI stays reliable. | 3 h | Dev | P0-1 |
| P0-3 | **Developer ID and notarization.** Join the Apple Developer Program, create a Developer ID Application certificate, save a `notarytool` profile, package with `DEVELOPER_ID_APPLICATION` and `NOTARY_PROFILE`, publish the release with **the zip uploaded before the `.sha256`** (see Risks). | 3 h plus Apple wait | Dev | Apple enrollment |
| P0-4 | **"Labs" switch for unproven features.** Hide Vault, Sanitize (metadata, redaction, shredder), AI watermark tools, AI token swap, Clipboard Guard, Consolidate and Own Your Data behind a Settings → Labs toggle, off by default. The beta sidebar keeps Today, Pulse, Tidy, Duplicates, Apps, Startup, Treemap, Drives, iCloud and Automate. | 4 h | Dev | P0-1 |
| P0-5 | **Claims audit.** Remove or prove every security claim in the UI and README: "hardware-backed", "DoD 5220.22-M" (and the wrong "bitwise complement" text), "Zero-Risk", "100% safe", "machine learning", and never "post-quantum". Replace with plain, accurate wording ("AES-256, keys in your Keychain"). | 3 h | Dev | None |
| P1-1 | **"Undo last clean."** Record each item's Trash location (`trashItem(at:resultingItemURL:)`) in the audit log and add a "Put back" button on the clean summary and in Automate history. This is the visible proof of the review-first promise. | 5 h | Dev | P0-1 |
| P1-2 | **Move the updater to Sparkle 2.** Use an EdDSA-signed appcast and keep the Developer ID team check. Retire the custom download/swap code. | 6 h | Dev | P0-3 |
| P1-3 | **First-run onboarding.** Three screens: what Storage Pal does and doesn't do; why Full Disk Access helps and how to grant it (existing deep link); "everything goes to Trash, you can undo". | 4 h | Dev | P0-4 |
| P1-4 | **Beta feedback loop.** An opt-in crash and error report (off by default, using the existing `AppErrorLogService` export), a "Send feedback" menu item, and a beta tester note in the About box. | 3 h | Dev | None |
| P2-1 | **Make the privacy tools fail closed** (still in Labs). Strip image metadata properly (`CGImageDestinationCopyImageSource` with metadata removal) and prove it with `exiftool` fixture tests. Abort PDF redaction if any page can't be rasterised instead of inserting the original page. | 4 h | Dev | P0-4 |
| P2-2 | **Fix automation bookkeeping.** After an external-drive move, remove only the files that actually moved from the list (`AppModel` currently drops the first N). Delete the always-false cross-volume check. | 2 h | Dev | None |

### Planned Capacity: 50 hours | Sprint Load: 35 hours of P0+P1 (70%), 41 hours with P2 stretch (82%)

### Out of this sprint (next sprint candidates)
- **Vault hardening** (Vault stays in Labs until this is done):
  - Tie the key to Touch ID/password with `kSecAttrAccessControl` (needs the data-protection keychain, so a Developer ID build first)
  - A recovery export or passphrase for moving to a new Mac
  - Encrypted file names in the manifest
  - Clearing the decrypted-preview temp folder at launch
- **Accessibility:** the baseline scores 4.8/10. VoiceOver labels on icon-only buttons, Dynamic Type, keyboard navigation.
- **Product decision on the clinical de-identification and token-swap work:** a short discovery spike (about 5 clinician or legal interviews) before deciding whether it becomes its own product. Regulated use needs validation and a data-protection impact assessment.
- **Product decision on the AI-watermark "burstiness / token bias" tools:** recommend cutting them. They read as AI-detector evasion and don't fit a calm storage brand.

### Risks
| Risk | Impact | Mitigation |
|------|--------|------------|
| Apple Developer enrollment takes longer than expected (especially as an organisation needing a D-U-N-S number) | No notarized build means no beta | Enroll on day 1. Individual enrollment is usually fastest. Everything else continues in parallel. |
| Fixes were written without a Swift compiler | Compile errors or a behaviour gap on first Mac build | P0-1 is first and time-boxed. New unit tests cover the key rules: orphan matching, trash naming, key policy, updater checks. |
| Users on 0.23.0 still have the old updater. It picks the first release asset whose name ends in `.zip` **or contains "Storage"**, so it could download `Storage Pal.zip.sha256` instead of the app. | 0.23.0 users can't update in-app | Upload `Storage Pal.zip` **before** the `.sha256` file on the first release. Also link the release page in release notes. |
| The first Developer ID build changes the app's signature, so macOS may ask testers to allow Keychain access for the vault | A tester clicks Deny | The vault now stays locked and explains how to fix it instead of making a new key. Mention "choose Always Allow" in the beta notes. |
| Scope creep: new features instead of hardening | Beta slips again | The sprint goal is the filter. New feature ideas go to the backlog, not this sprint. |

### Definition of Done
- [ ] Built and tested on a Mac (`swift build && swift test`) and green in macOS CI
- [ ] Code reviewed and merged
- [ ] Nothing permanently deletes user data, and every clean can be undone from Trash
- [ ] No new user-facing claim without a test or source that proves it
- [ ] CHANGELOG and README updated
- [ ] Product sign-off on the beta build

### Manual QA checklist (P0-1)
1. **Quick Clean on Today, then the "Detailed Review" sheet.** Leftovers and build folders are unticked. No "Trash" item appears. After cleaning, items are in Trash and Finder's "Put Back" works.
2. **Untick one browser and clean.** That browser's cache is untouched.
3. **Orphan scan.** None of these appear: `MobileSync`, `FileProvider`, `UBF8T346G9.Office`, `group.com.apple.*`. Adobe and Setapp data don't appear while those apps are installed.
4. **Lock a file** (`chflags uchg`) **and clean it.** It goes to Trash. A file in a read-only folder fails cleanly and keeps its permissions.
5. **Vault.** Unlock an existing vault after updating: the files open. Deny the Keychain prompt: the vault stays locked with an explanation, and no new key appears in Keychain Access.
6. **Token swap.** Sessions from 0.23.0 still list. `TokenSessions/` holds `.session` files only, not `.json`.
7. **Updater on an ad-hoc build.** It shows "isn't signed with a Developer ID" and an "Open Release Page" button.

### Key Dates
| Date | Event |
|------|-------|
| Mon 4 Jan 2027 | Sprint start. Enroll in the Apple Developer Program. Run P0-1 on a Mac. |
| Fri 8 Jan 2027 | Mid-sprint check-in: P0s done? Notarization working? |
| Thu 14 Jan 2027 | Code freeze. Package and notarize the beta build. |
| Fri 15 Jan 2027 | Sprint end and demo. Retro. |
| Mon 18 Jan 2027 | Invite the first 10–20 beta testers. Hold advertising until the first round of feedback is in. |
