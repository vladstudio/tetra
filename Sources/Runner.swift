import Foundation
import MacAppKit
import os

enum TetraError: LocalizedError {
    case unknownCommand(String)
    case commandFailed(String, String)
    case commandTimeout(String)
    case tooManyProcesses
    case invalidPrompt(String)
    case unknownLLM(String)
    case llmFailed(String)

    var errorDescription: String? {
        switch self {
        case .unknownCommand(let name): return "Unknown command: \(name)"
        case .commandFailed(let name, let stderr): return "\(name): \(stderr)"
        case .commandTimeout(let name): return "\(name): timed out after 30s"
        case .tooManyProcesses: return "Too many commands running — try again shortly"
        case .invalidPrompt(let msg): return "Invalid prompt: \(msg)"
        case .unknownLLM(let name): return "Unknown LLM: \(name)"
        case .llmFailed(let msg): return "LLM request failed: \(msg)"
        }
    }
}

struct CommandItem: Pickable, Sendable {
    enum Kind: Sendable { case prompt, script }
    let name: String
    let kind: Kind
    var displayText: String { name }
    var searchText: String { name }
}

final class CommandRunner: Sendable {
    static let shared = CommandRunner()

    let commandsDir = ConfigDir.url(for: "tetra").appendingPathComponent("commands")
    private let activeCount = OSAllocatedUnfairLock(initialState: 0)

    /// Hidden from the command list but runnable by name — the "custom" fallback
    /// triggered when the picker has no matches and the user hits Enter.
    static let customFileName = "Custom.prompt.md"

    func listCommandItems() -> [CommandItem] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: commandsDir, includingPropertiesForKeys: nil) else { return [] }
        var byName: [String: CommandItem] = [:]
        for file in files.sorted(by: { commandPriority($0) < commandPriority($1) }) {
            let fileName = file.lastPathComponent
            guard !fileName.hasPrefix("."), fileName != Self.customFileName else { continue }
            let name = commandName(for: file)
            if byName[name] == nil {
                byName[name] = CommandItem(name: name, kind: isPromptCommand(file) ? .prompt : .script)
            }
        }
        return byName.values.sorted { $0.name < $1.name }
    }

    func listCommands() -> [String] {
        listCommandItems().map(\.name)
    }

    func run(command: String, input: String, args: [String: String] = [:]) async throws -> String {
        let count = activeCount.withLock { $0 += 1; return $0 }
        defer { activeCount.withLock { $0 -= 1 } }
        guard count <= 8 else { throw TetraError.tooManyProcesses }

        guard let commandFile = findCommand(named: command) else {
            throw TetraError.unknownCommand(command)
        }

        if isPromptCommand(commandFile) {
            return try await PromptCommand.run(path: commandFile, input: input, args: args)
        }

        var env = ProcessInfo.processInfo.environment
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }

        let (executable, processArgs) = interpreter(for: commandFile)
            .map { (URL(fileURLWithPath: $0.0), $0.1) }
            ?? (commandFile, [])

        let output: ProcessOutput
        do {
            output = try await AsyncProcess.run(
                executable: executable,
                arguments: processArgs,
                environment: env,
                input: Data(input.utf8),
                timeout: .seconds(30)
            )
        } catch AsyncProcessError.timedOut {
            throw TetraError.commandTimeout(command)
        }

        if output.status != 0 {
            let stderr = String(data: output.stderr, encoding: .utf8) ?? ""
            throw TetraError.commandFailed(command, stderr)
        }

        return String(data: output.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func createSampleCommands() {
        try? FileManager.default.createDirectory(at: commandsDir, withIntermediateDirectories: true)
        writeScript("Uppercase.sh", "#!/bin/bash\ntr '[:lower:]' '[:upper:]'")
        writeScript("Lowercase.sh", "#!/bin/bash\ntr '[:upper:]' '[:lower:]'")
        writeScript("Trim.sh", "#!/bin/bash\nsed 's/^[[:space:]]*//;s/[[:space:]]*$//'")
    }

    private func writeScript(_ name: String, _ content: String) {
        let url = commandsDir.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try? content.write(to: url, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func findCommand(named name: String) -> URL? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: commandsDir, includingPropertiesForKeys: nil) else { return nil }
        return files
            .filter { !$0.lastPathComponent.hasPrefix(".") }
            .sorted { commandPriority($0) < commandPriority($1) }
            .first { commandName(for: $0) == name }
    }

    private func commandPriority(_ url: URL) -> Int {
        isPromptCommand(url) ? 0 : 1
    }

    private func isPromptCommand(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased().hasSuffix(".prompt.md")
    }

    private func commandName(for url: URL) -> String {
        let name = url.lastPathComponent
        if name.lowercased().hasSuffix(".prompt.md") {
            return String(name.dropLast(".prompt.md".count))
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private func interpreter(for path: URL) -> (String, [String])? {
        switch path.pathExtension.lowercased() {
        case "sh", "bash": return ("/bin/bash", [path.path])
        case "py":         return ("/usr/bin/env", ["python3", path.path])
        case "rb":         return ("/usr/bin/env", ["ruby", path.path])
        case "js":         return ("/usr/bin/env", ["node", path.path])
        default:           return nil
        }
    }
}
