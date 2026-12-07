import MacAppKit
import SwiftUI

@Observable
@MainActor
final class CommandState {
    static let shared = CommandState()

    private struct Entry {
        let id: UUID
        let command: String
        var process: Process?
        var isCancelled = false
        let cancel: () -> Void
    }

    private var active: [Entry] = []

    var isRunning: Bool { !active.isEmpty }
    var runningCommand: String? { active.last?.command }

    func cancel() {
        for i in active.indices {
            active[i].isCancelled = true
            active[i].process?.terminate()
            active[i].cancel()
        }
    }

    func run(command: String, input: String, args: [String: String] = [:]) async throws -> String {
        let id = UUID()
        let task = Task {
            try await CommandRunner.shared.run(command: command, input: input, args: args) { process in
                Task { @MainActor in
                    guard let idx = self.active.firstIndex(where: { $0.id == id }) else { return }
                    if self.active[idx].isCancelled {
                        process.terminate()
                    } else {
                        self.active[idx].process = process
                    }
                }
            }
        }
        active.append(Entry(id: id, command: command, cancel: { task.cancel() }))
        defer { active.removeAll { $0.id == id } }

        let result: Result<String, Error>
        do {
            result = .success(try await task.value)
        } catch {
            result = .failure(error)
        }
        if task.isCancelled { throw CancellationError() }
        return try result.get()
    }
}

@Observable
@MainActor
final class AppStatus {
    static let shared = AppStatus()
    var configError: String?
    var serverError: String?
    var lastError: String?
    var port: Int = 24100
}

@main
struct TetraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    private let commandState = CommandState.shared
    private let appStatus = AppStatus.shared

    private static let menuBarIcon = loadIcon("MenuBarIcon")
    private static let thinkIcon = loadIcon("ThinkIcon")
    private static let warningIcon = loadIcon("WarningIcon")

    private static func loadIcon(_ name: String) -> NSImage {
        if let url = Bundle.main.url(forResource: name, withExtension: "png"),
           let img = NSImage(contentsOf: url)
        {
            img.size = NSSize(width: 18, height: 18)
            img.isTemplate = true
            return img
        }
        return NSImage(systemSymbolName: "text.cursor", accessibilityDescription: "Tetra")!
    }

    private var hasError: Bool {
        appStatus.configError != nil
            || appStatus.serverError != nil
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
        } label: {
            Image(nsImage: commandState.isRunning ? Self.thinkIcon
                : hasError ? Self.warningIcon
                : Self.menuBarIcon)
        }
    }
}

// MARK: - AppDelegate

class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var previousApp: NSRunningApplication?
    private var server = TetraServer()
    private var activePort: UInt16 = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        LoginItem.enableOnFirstLaunch()
        let config = ConfigManager.shared.config

        // Track the last non-Tetra frontmost app (seed with current)
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            AppDelegate.previousApp = front
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
            MainActor.assumeIsolated {
                AppDelegate.previousApp = app
            }
        }

        // Start server
        if (1...65535).contains(config.server.port) {
            activePort = UInt16(config.server.port)
            AppStatus.shared.serverError = server.start(port: activePort)
        } else {
            AppStatus.shared.serverError = "Invalid port: \(config.server.port)"
        }

        AppStatus.shared.port = config.server.port

        // Watch config for changes
        ConfigManager.shared.onChange = { [weak self] in
            guard let self else { return }
            let c = ConfigManager.shared.config
            if (1...65535).contains(c.server.port) {
                let newPort = UInt16(c.server.port)
                if newPort != self.activePort {
                    self.server.stop()
                    AppStatus.shared.serverError = self.server.start(port: newPort)
                    self.activePort = newPort
                }
            } else {
                AppStatus.shared.serverError = "Invalid port: \(c.server.port)"
            }
            AppStatus.shared.port = c.server.port
            print("[Tetra] Config reloaded")
        }

        // Prompt for Accessibility permission
        Permissions.request(.accessibility)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        CommandPicker.shared.showFromMenu()
        return false
    }
}

// MARK: - Shared

@MainActor
func runCommand(command: String, text: String) async {
    guard !CommandState.shared.isRunning else {
        NSSound.beep()
        return
    }
    do {
        let result = try await CommandState.shared.run(command: command, input: text)
        if !result.isEmpty { TextInjector.inject(result) }
    } catch is CancellationError {
        return
    } catch {
        AppStatus.shared.lastError = error.localizedDescription
        NSSound.beep()
    }
}

// MARK: - Menu Bar View

struct MenuBarView: View {
    @State private var launchAtLogin = LoginItem.isEnabled
    @State private var accessibilityGranted = Permissions.isGranted(.accessibility)

    var body: some View {
        let status = AppStatus.shared

        if !accessibilityGranted {
            Button("Grant Accessibility Permission") {
                Permissions.openSettings(.accessibility)
            }

            Divider()
        }

        if let err = status.configError {
            Section("Config Error") {
                Text(err).font(.caption).foregroundStyle(.red)
                Button("Open Config") {
                    let path = ConfigDir.url(for: "tetra").appendingPathComponent("config.json")
                    NSWorkspace.shared.open(path)
                }
            }
            Divider()
        }

        if let err = status.serverError {
            Text("Server: \(err)").font(.caption).foregroundStyle(.red)
        }

        if let err = status.lastError {
            Text(err).font(.caption).foregroundStyle(.red)
            Button("Dismiss") { AppStatus.shared.lastError = nil }
        }

        if status.serverError != nil || status.lastError != nil {
            Divider()
        }

        if CommandRunner.shared.listCommands().isEmpty {
            Text("No commands yet").foregroundStyle(.secondary)
            Button("Create Sample Commands") {
                CommandRunner.shared.createSampleCommands()
            }
        } else if let running = CommandState.shared.runningCommand {
            Text("Running: \(running)...").foregroundStyle(.secondary)
            Button("Cancel") { CommandState.shared.cancel() }
        } else {
            Button("Show Commands") {
                CommandPicker.shared.showFromMenu()
            }
        }

        Divider()

        Button("Open Commands Folder") {
            let dir = CommandRunner.shared.commandsDir
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        }

        Button("Open Config") {
            let path = ConfigDir.url(for: "tetra").appendingPathComponent("config.json")
            NSWorkspace.shared.open(path)
        }

        Toggle("Start at Login", isOn: $launchAtLogin)
            .onAppear { launchAtLogin = LoginItem.isEnabled }
            .onChange(of: launchAtLogin) { _, on in
                if on { LoginItem.enable() } else { LoginItem.disable() }
                launchAtLogin = LoginItem.isEnabled
            }

        Button("About Tetra") {
            NSWorkspace.shared.open(URL(string: "https://apps.vlad.studio/tetra")!)
        }

        Divider()

        if status.serverError == nil {
            Text(verbatim: "Server: localhost:\(status.port)")
        }
        Divider()

        Button("Quit") { NSApp.terminate(nil) }
            .onAppear {
                accessibilityGranted = Permissions.isGranted(.accessibility)
            }
    }

}
