import Foundation
import MacAppKit

struct TetraConfig: Codable, Sendable {
    var server: ServerConfig = ServerConfig()
    var llms: [String: LLMConfig] = [:]
    /// Transform clipboard text when nothing is selected.
    var clipboardFallback: Bool = true

    init(server: ServerConfig = ServerConfig(), llms: [String: LLMConfig] = [:],
         clipboardFallback: Bool = true) {
        self.server = server
        self.llms = llms
        self.clipboardFallback = clipboardFallback
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        server = try container.decodeIfPresent(ServerConfig.self, forKey: .server) ?? ServerConfig()
        llms = try container.decodeIfPresent([String: LLMConfig].self, forKey: .llms) ?? [:]
        clipboardFallback = try container.decodeIfPresent(Bool.self, forKey: .clipboardFallback) ?? true
    }
}

struct ServerConfig: Codable, Sendable {
    var port: Int = 24100
}

struct LLMConfig: Codable, Sendable {
    var baseUrl: String
    var model: String
    var apiKey: String?
}

@MainActor
final class ConfigManager {
    static let shared = ConfigManager()

    private(set) var config: TetraConfig = TetraConfig()
    private let configDir: URL
    private let configFile: URL
    private var dirMonitor: DispatchSourceFileSystemObject?
    private var fileMonitor: DispatchSourceFileSystemObject?
    private var reloadTask: Task<Void, Never>?

    var onChange: (() -> Void)?

    private init() {
        ConfigDir.migrateDirectory(from: "~/.tetra", to: "tetra")
        configDir = ConfigDir.url(for: "tetra")
        configFile = configDir.appendingPathComponent("config.json")
        load()
        watchFile()
    }

    private func load() {
        if !FileManager.default.fileExists(atPath: configFile.path) {
            createDefaultConfig()
        }

        guard let data = try? Data(contentsOf: configFile) else { return }
        do {
            config = try JSONDecoder().decode(TetraConfig.self, from: data)
            AppStatus.shared.configError = nil
        } catch {
            let msg = error.localizedDescription
            print("[Tetra] Config parse error: \(msg)")
            AppStatus.shared.configError = msg
        }
    }

    private func createDefaultConfig() {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let defaultConfig = TetraConfig(
            server: ServerConfig(port: 24100),
            llms: [
                "local-gemma": LLMConfig(baseUrl: "http://localhost:11434/v1", model: "gemma3:4b"),
            ]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(defaultConfig) {
            try? data.write(to: configFile)
        }
    }

    private func watchFile() {
        // Watch the directory to catch atomic saves (write tmp + rename, which
        // invalidates the file fd), and separately watch the file to catch
        // in-place edits (which don't change the directory).
        watchDir()
        watchFileFd()
    }

    private func watchDir() {
        dirMonitor = makeMonitor(url: configDir, events: [.write, .rename])
    }

    private func watchFileFd() {
        fileMonitor?.cancel()
        fileMonitor = makeMonitor(url: configFile, events: [.write, .extend, .delete, .rename])
    }

    private func makeMonitor(url: URL, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: events, queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.scheduleReload() }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            load()
            watchFileFd()
            onChange?()
        }
    }
}
