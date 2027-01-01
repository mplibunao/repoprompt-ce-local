import Foundation
import OSLog

/// The one text that a question to Antigravity sends. A message over the size limit leaves out what `agy` can read
/// itself.
struct AntigravityOraclePrompt {
    /// A margin under the 192,000 UTF-8 bytes after which an older `agy` dropped the rest of a message without an error.
    static let byteLimit = 180_000
    private static let log = Logger(subsystem: "com.repoprompt.agents", category: "AntigravityOraclePrompt")

    let text: String
    /// Holds the file map and the diff when the message is over the limit without the file contents. `agy` has to
    /// get it as a folder of its workspace, and it has to be removed once the process has ended.
    let privateFolder: URL?
    let workingFolder: String
    /// The project's other folders, then the private folder.
    let additionalFolders: [String]

    private init(text: String, access: OracleProjectAccess, privateFolder: URL? = nil) {
        self.text = text
        self.privateFolder = privateFolder
        workingFolder = access.roots[0].physicalPath
        additionalFolders = access.roots.dropFirst().map(\.physicalPath) + [privateFolder?.path].compactMap(\.self)
    }

    /// The first of these that is within the limit: the whole message, then the selected files replaced by their
    /// paths, then also the file map and the diff written to a private folder. A message over the limit even then
    /// is refused.
    static func make(
        for message: AIMessage,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> AntigravityOraclePrompt {
        guard let access = message.projectAccess else {
            throw AIProviderError.invalidConfiguration(detail: AntigravityACPAgentProvider.needsProjectFolder)
        }
        let whole = render(message, access: access, replacing: [:])
        if whole.utf8.count <= byteLimit {
            return AntigravityOraclePrompt(text: whole, access: access)
        }

        // A saved order can name a section twice.
        let sent = message.promptSectionsOrder.reduce(into: [PromptSection]()) { unique, section in
            if !message.disabledPromptSections.contains(section), !unique.contains(section) {
                unique.append(section)
            }
        }
        var readList: [String] = []
        if sent.contains(.fileContents), !access.files.isEmpty {
            readList = ["The files picked for this question don't fit in this message. Read all of them before you answer:"]
                + access.files.map { "- \($0.physicalPath)\(linesSuffix($0.lineRanges))" }
            let withoutFiles = render(
                message,
                access: access,
                replacing: replacements(readList: readList, moved: [], sent: sent)
            )
            if withoutFiles.utf8.count <= byteLimit {
                return AntigravityOraclePrompt(text: withoutFiles, access: access)
            }
        }

        let movable: [(section: PromptSection, fileName: String, content: String)] = [
            (.fileMap, "file_map.txt", message.fileTree),
            (.gitDiff, "git_diff.txt", message.gitDiff ?? "")
        ]
        let moved = sent.compactMap { section in movable.first { $0.section == section && !$0.content.isEmpty } }
        let folder = moved.isEmpty
            ? nil
            : temporaryDirectory.appendingPathComponent("rp-agy-oracle-\(UUID().uuidString)", isDirectory: true)
        if let folder {
            readList += ["The file map and the Git diff don't fit either. Read them before you answer:"]
                + moved.map { "- \(folder.appendingPathComponent($0.fileName).path)" }
        }
        let shortest = render(
            message,
            access: access,
            replacing: replacements(readList: readList, moved: moved.map(\.section), sent: sent)
        )
        guard shortest.utf8.count <= byteLimit else {
            throw AIProviderError.invalidConfiguration(
                detail: "The message is \(shortest.utf8.count) bytes even without the parts that Antigravity can read "
                    + "itself, and Antigravity takes at most \(byteLimit). Shorten the question or start a new chat."
            )
        }
        if let folder {
            try writePrivateFolder(folder, files: moved.map { ($0.fileName, $0.content) })
        }
        return AntigravityOraclePrompt(text: shortest, access: access, privateFolder: folder)
    }

    /// Call once the `agy` process has ended, also after a cancel or a failure.
    func removePrivateFolder() {
        guard let privateFolder else { return }
        Self.remove(privateFolder)
    }

    /// The app's instructions, then the conversation with the packed context and the project note before the question.
    private static func render(
        _ message: AIMessage,
        access: OracleProjectAccess,
        replacing replacements: [PromptSection: String]
    ) -> String {
        let tail = [message.buildTail(embedSystemPrompt: false, replacingSections: replacements), access.note]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        return [message.systemPrompt, message.conversationTranscript(tail: tail)]
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    /// The read list stands in place of the file contents, or of the first section moved out when the file contents are
    /// switched off.
    private static func replacements(
        readList: [String],
        moved: [PromptSection],
        sent: [PromptSection]
    ) -> [PromptSection: String] {
        var result: [PromptSection: String] = [:]
        for section in moved {
            result[section] = ""
        }
        guard !readList.isEmpty else { return result }
        let block = "<selected_files>\n" + readList.joined(separator: "\n") + "\n</selected_files>"
        if sent.contains(.fileContents) {
            result[.fileContents] = block
        } else if let first = moved.first {
            result[first] = block
        }
        return result
    }

    private static func linesSuffix(_ ranges: [LineRange]?) -> String {
        guard let ranges else { return "" }
        return " (lines \(ranges.map(PromptPackagingService.formatRange).joined(separator: ", ")))"
    }

    /// Only this user can open the folder and its files, because they hold the project's file map and diff.
    private static func writePrivateFolder(_ folder: URL, files: [(name: String, content: String)]) throws {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw AIProviderError.invalidConfiguration(
                detail: "Couldn't create `\(folder.path)` for Antigravity to read: \(error.localizedDescription)"
            )
        }
        for file in files {
            let url = folder.appendingPathComponent(file.name)
            do {
                try Data(file.content.utf8).write(to: url, options: .withoutOverwriting)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch {
                remove(folder)
                throw AIProviderError.invalidConfiguration(
                    detail: "Couldn't write `\(url.path)` for Antigravity to read: \(error.localizedDescription)"
                )
            }
        }
    }

    /// A folder left behind holds the project's file map and diff, so a failed removal is logged.
    private static func remove(_ folder: URL) {
        do {
            try FileManager.default.removeItem(at: folder)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            log.error("Couldn't remove \(folder.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
