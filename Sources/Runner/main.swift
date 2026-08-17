//
//  main.swift
//  GameStub
//
//  Created by AnemoFlower on 2026/3/6.
//

import Foundation
import AppKit
import SwiftUI

// MARK: - Config

struct GameStubConfig: Codable {
    var targetExecutable: String?
    var testArguments: [String]?
}

func configURL() -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("GameStub/config.json", isDirectory: false)
}

func loadConfig() -> GameStubConfig? {
    guard let data = try? Data(contentsOf: configURL()) else { return nil }
    return try? JSONDecoder().decode(GameStubConfig.self, from: data)
}

@discardableResult
func saveConfig(_ config: GameStubConfig) -> Bool {
    let url = configURL()
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(config).write(to: url, options: .atomic)
        return true
    } catch {
        return false
    }
}

// MARK: - GUI mode (opened with no arguments)

@MainActor
final class GUIViewModel: ObservableObject {
    @Published var targetExecutable: String = ""
    @Published var testArguments: String = "-version"
    @Published var output: String = ""
    @Published var status: String = "Events will appear here."
    @Published var testing: Bool = false

    func load() {
        if let config = loadConfig() {
            targetExecutable = config.targetExecutable ?? ""
            testArguments = config.testArguments?.joined(separator: " ") ?? "-version"
        }
    }

    func save() {
        let args = testArguments.split(separator: " ").map(String.init)
        let config = GameStubConfig(targetExecutable: targetExecutable.isEmpty ? nil : targetExecutable,
                                    testArguments: args.isEmpty ? nil : args)
        status = saveConfig(config) ? "Saved \(configURL().path)" : "Failed to save config"
    }

    func browse() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"
        if panel.runModal() == .OK, let url = panel.url {
            targetExecutable = url.path
        }
    }

    func test() {
        guard !targetExecutable.isEmpty else {
            status = "Set a target executable first."
            return
        }
        let launcherURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/launcher")
        guard FileManager.default.isExecutableFile(atPath: launcherURL.path) else {
            status = "launcher binary not found at \(launcherURL.path)"
            return
        }

        let args = testArguments.split(separator: " ").map(String.init)
        let process = Process()
        process.executableURL = launcherURL
        process.arguments = [targetExecutable] + args

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        output = ""
        status = "Launching \(targetExecutable) \(testArguments)…"
        testing = true

        let readPipeToOutput: (Pipe) -> Void = { pipe in
            DispatchQueue.global(qos: .utility).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                if let text = String(data: data, encoding: .utf8) {
                    Task { @MainActor in
                        self.output += text
                    }
                }
            }
        }
        readPipeToOutput(outPipe)
        readPipeToOutput(errPipe)

        process.terminationHandler = { p in
            Task { @MainActor in
                self.testing = false
                self.status += "\nExit code: \(p.terminationStatus)"
            }
        }

        do {
            try process.run()
        } catch {
            testing = false
            status = "Failed to start launcher: \(error.localizedDescription)"
        }
    }
}

struct ConfigView: View {
    @StateObject private var model = GUIViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("GameStub")
                .font(.title2).bold()
            Text("Proxy any executable through macOS Game Mode. Configure the target, then point your launcher at:")

            HStack {
                Text(launcherPath)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
                Button("Copy path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(launcherPath, forType: .string)
                }
            }

            HStack {
                TextField("Target executable (e.g. /path/to/java)", text: $model.targetExecutable)
                    .textFieldStyle(.roundedBorder)
                Button("Browse…") { model.browse() }
            }

            HStack {
                Text("Test arguments:")
                TextField("-version", text: $model.testArguments)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                Button("Save") { model.save() }
                Button(model.testing ? "Running…" : "Test launch") { model.test() }
                    .disabled(model.testing)
            }

            Text(model.status)
                .font(.caption)
                .foregroundStyle(model.testing ? Color.secondary : Color.red)
                .lineLimit(3)

            ScrollView {
                Text(model.output.isEmpty ? "(no output yet — press Test launch)" : model.output)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: .infinity)
            .padding(6)
            .background(Color.black.opacity(0.06))
            .cornerRadius(6)
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 420)
        .onAppear { model.load() }
    }

    private var launcherPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/launcher").path
    }
}

@MainActor
func runGUI() -> Never {
    let delegate = GUIApplicationDelegate()
    let app = NSApplication.shared
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
    exit(0)
}

final class GUIApplicationDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let window = NSWindow(
            contentRect: .init(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "GameStub"
        window.contentView = NSHostingView(rootView: ConfigView())
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

// MARK: - Argument parsing

guard CommandLine.arguments.count > 1 else {
    runGUI()
}

let arguments: [String] = Array(CommandLine.arguments.dropFirst())

var holder: Bool = false
var workingDirectory: String?
var socketPath: String?
var javaArguments: [String]?

for (index, arg) in arguments.enumerated() {
    if arg == "-h" || arg == "--holder" {
        holder = true
    } else if arg == "-w" || arg == "--working-directory" {
        guard index + 1 < arguments.count else { exit(1) }
        workingDirectory = arguments[index + 1]
    } else if arg == "--socket-path" {
        guard index + 1 < arguments.count else { exit(1) }
        socketPath = arguments[index + 1]
    } else if arg == "--args" {
        javaArguments = Array(arguments.dropFirst(index + 1))
        break
    }
}

@MainActor
func launch() {
    guard let javaArguments else { exit(1) }
    let executablePath: String = javaArguments[0]
    let argv: [UnsafeMutablePointer<CChar>?] = javaArguments.map { strdup($0) } + [nil]
    argv.withUnsafeBufferPointer { buffer in
        execv(executablePath, buffer.baseAddress)
        perror("execv")
    }
    exit(1)
}

func connectSocket(at path: String) -> Int32? {
    let sockfd: Int32 = socket(AF_UNIX, SOCK_STREAM, 0)
    if sockfd < 0 {
        perror("socket")
        return nil
    }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)

    let bytes = path.utf8CString
    let sunPathCapacity: Int = MemoryLayout.size(ofValue: addr.sun_path)

    guard bytes.count <= sunPathCapacity else {
        fputs("socket path too long (len=\(bytes.count), cap=\(sunPathCapacity))\n", stderr)
        close(sockfd)
        return nil
    }

    withUnsafeMutablePointer(to: &addr.sun_path) { sunptr in
        let dst = UnsafeMutableRawPointer(sunptr).assumingMemoryBound(to: CChar.self)
        _ = bytes.withUnsafeBufferPointer { src in
            memcpy(dst, src.baseAddress, bytes.count)
        }
    }
    let len = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count)
    let result = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(sockfd, $0, len)
        }
    }
    if result != 0 {
        perror("connect")
        close(sockfd)
        return nil
    }
    return sockfd
}

@Sendable
func send(data: Data, to sockfd: Int32, type: UInt8, queue: DispatchQueue, completion: (@Sendable () -> Void)? = nil) {
    // Frame format: [type: UInt8][payloadLength: UInt32 LE][payload]
    var header = Data()
    header.append(type)
    var length = UInt32(data.count).littleEndian
    withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
    let payload = header + data
    queue.async {
        payload.withUnsafeBytes {
            let base = $0.baseAddress?.assumingMemoryBound(to: UInt8.self)
            var written: Int = 0
            while written < payload.count {
                let rc = write(sockfd, base! + written, payload.count - written)
                if rc <= 0 { break }
                written += rc
            }
            completion?()
        }
    }
}

func handlePipe(_ pipe: Pipe, to sockfd: Int32, error: Bool, queue: DispatchQueue, group: DispatchGroup) {
    let handle: FileHandle = pipe.fileHandleForReading
    group.enter()
    DispatchQueue.global().async {
        while true {
            let data: Data = handle.availableData
            if data.isEmpty { break }
            send(data: data, to: sockfd, type: error ? 1 : 0, queue: queue)
        }
        group.leave()
    }
}

class ApplicationDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        launch()
    }
}

guard let javaArguments, !javaArguments.isEmpty else {
    exit(1)
}

if holder {
    guard let workingDirectory, let socketPath else {
        exit(1)
    }

    guard let sockfd: Int32 = connectSocket(at: socketPath) else {
        exit(1)
    }
    let socketQueue: DispatchQueue = .init(label: "socket_write_queue")

    let process: Process = .init()
    process.executableURL = Bundle.main.executableURL
    process.arguments = ["--args"] + javaArguments
    process.currentDirectoryURL = .init(filePath: workingDirectory)

    let outputPipe: Pipe = .init()
    let errorPipe: Pipe = .init()
    process.standardOutput = outputPipe
    process.standardError = errorPipe

    let drainGroup = DispatchGroup()

    process.terminationHandler = { process in
        let data: Data = withUnsafeBytes(of: process.terminationStatus) { Data($0) }
        drainGroup.notify(queue: socketQueue) {
            send(data: data, to: sockfd, type: 0xFF, queue: socketQueue) {
                exit(process.terminationStatus)
            }
        }
    }

    try process.run()

    handlePipe(outputPipe, to: sockfd, error: false, queue: socketQueue, group: drainGroup)
    handlePipe(errorPipe, to: sockfd, error: true, queue: socketQueue, group: drainGroup)

    dispatchMain()
} else {
    let delegate = ApplicationDelegate()
    NSApplication.shared.delegate = delegate
    NSApplication.shared.run()
}