import AppKit
import SwiftUI

/// Show the cause of a blocked save and offer only the actions safe for this file.
struct GlobalSettingsPersistenceBlockBanner: View {
    let allowsSessionDismissal: Bool

    @ObservedObject private var store = GlobalSettingsStore.shared
    @State private var isPresentingImportConfirmation = false
    @State private var isPresentingResetConfirmation = false
    @State private var recoveryActionError: String?

    init(allowsSessionDismissal: Bool) {
        self.allowsSessionDismissal = allowsSessionDismissal
    }

    var body: some View {
        if let reason = store.persistenceBlockReason,
           !isDismissed
        {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(reason.message)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if allowsSessionDismissal {
                        Button {
                            store.dismissCurrentPersistenceBlockForSession()
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.plain)
                        .hoverTooltip("Dismiss for this session")
                        .accessibilityLabel("Dismiss settings warning for this session")
                    }
                }
                if let recoveryActionError {
                    Text(recoveryActionError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if reason == .saveFailed || reason == .writerBusy {
                        Button("Try again") {
                            recoveryActionError = store.retryBlockedPersistenceSave() ? nil : "RepoPrompt still couldn't save your settings."
                        }
                    }
                    if reason == .incompatibleSchema {
                        Button("Import compatible settings…") { isPresentingImportConfirmation = true }
                    }
                    if store.canReset {
                        Button("Reset global settings…") { isPresentingResetConfirmation = true }
                            .buttonStyle(.borderless)
                    }
                    Button("Show file") { revealGlobalSettingsFile() }
                        .buttonStyle(.borderless)
                        .hoverTooltip("Show globalSettings.json in Finder")
                    Spacer(minLength: 0)
                }
            }
            .onChange(of: reason) { recoveryActionError = nil }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(nsColor: .windowBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .stroke(.orange.opacity(0.8), lineWidth: 1)
            }
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(.orange)
                    .frame(width: 4)
                    .padding(.vertical, 6)
            }
            .padding(.horizontal)
            .padding(.top, 6)
            .accessibilityElement(children: .contain)
            .confirmationDialog(
                "Import compatible settings?",
                isPresented: $isPresentingImportConfirmation,
                titleVisibility: .visible
            ) {
                Button("Back up file and import") {
                    recoveryActionError = store.importBlockedPersistenceAfterBackup()
                        ? nil
                        : "Import failed. Check the settings warning before trying again."
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "RepoPrompt will copy the current globalSettings.json to the Backups folder, then import the settings this build understands into a fresh current-schema file. Settings this build doesn't understand remain in the backup."
                )
            }
            .confirmationDialog(
                "Reset global settings?",
                isPresented: $isPresentingResetConfirmation,
                titleVisibility: .visible
            ) {
                Button("Back up file and reset", role: .destructive) {
                    recoveryActionError = store.recoverBlockedPersistenceAfterBackup()
                        ? nil
                        : "Reset failed. Check the settings warning before trying again."
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("RepoPrompt will copy globalSettings.json to the Backups folder and replace the file with your current settings, including unsaved changes.")
            }
        }
    }

    private var isDismissed: Bool {
        allowsSessionDismissal && store.isCurrentPersistenceBlockDismissedForSession
    }

    private func revealGlobalSettingsFile() {
        NSWorkspace.shared.activateFileViewerSelecting([GlobalSettingsFileStore.defaultFileURL()])
    }
}

extension GlobalSettingsPersistenceBlockReason {
    var message: String {
        switch self {
        case .changedOnDisk:
            "globalSettings.json changed on disk. Your unsaved settings are still in memory. Quit and reopen RepoPrompt to load the file, then reapply any changes you want to keep."
        case .missingOnDisk:
            "globalSettings.json is missing. Your current settings are still in memory. Restore the file, then quit and reopen RepoPrompt."
        case .writerBusy:
            "Another process is updating global settings. Your changes are still in memory. Choose Try again in RepoPrompt Settings when it finishes."
        case .loadFailed:
            "RepoPrompt couldn't load or finish updating global settings. Changes are only in memory. Check file access, then quit and reopen RepoPrompt."
        case let .unsupportedFutureSchema(onDiskVersion, supportedVersion):
            "Global settings can't be saved: this settings file was written by a newer RepoPrompt CE build (schema v\(onDiskVersion); this build supports v\(supportedVersion)). The file is preserved and won't be modified. Use that newer build, or explicitly reset if you want this build to take over the settings file."
        case .incompatibleSchema:
            "Global settings can't be saved: this settings file was written by a different or unrecognized RepoPrompt settings schema. The file is preserved and won't be modified. Changes won't persist until you import or recover."
        case .corruptUnrecoverable:
            "Global settings can't be saved: the settings file is unreadable and couldn't be backed up. Changes won't persist until you recover."
        case .saveFailed:
            "Global settings can't be saved: RepoPrompt couldn't write globalSettings.json. Check file permissions or available disk space, then try again."
        case .automaticSchemaNormalizationFailed:
            "Global settings can't be saved: RepoPrompt identified a same-lineage schema v4 file that may only require schema v2, but couldn't safely verify, back up, and atomically normalize it. The original file is preserved. You can show the file or explicitly reset after a backup."
        }
    }
}
