//
//  main.swift
//  GameStub
//
//  Created by AnemoFlower on 2026/3/6.
//

import Foundation
import AppKit

func log(_ message: String, error: Bool = false) {
    fputs("[GameStub Launcher] \(message)\n", error ? stderr : stdout)
    fflush(error ? stderr : stdout)
}

func cleanup(_ socketPath: String, _ sockfd: Int32) {
    close(sockfd)
    unlink(socketPath)
}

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

// MARK: - Socket setup

func makeServerSocket() -> (String, Int32) {
    let socketPath = "/tmp/gamestub-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8)).sock"
    unlink(socketPath)

    let sockfd = socket(AF_UNIX, SOCK_STREAM, 0)
    if sockfd < 0 {
        perror("socket")
        log("Unable to create socket, exiting", error: true)
        exit(1)
    }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    strcpy(&addr.sun_path.0, socketPath)
    let bindResult: Int32 = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(sockfd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if bindResult != 0 {
        perror("bind")
        log("Unable to bind socket, exiting", error: true)
        cleanup(socketPath, sockfd)
        exit(1)
    }

    return (socketPath, sockfd)
}

func acceptWithTimeout(serverSocket: Int32, timeoutMilliseconds: Int32) -> Int32? {
    var pfd = pollfd()
    pfd.fd = serverSocket
    pfd.events = Int16(POLLIN)
    pfd.revents = 0

    let rc = poll(&pfd, 1, timeoutMilliseconds)
    if rc == 0 {
        return nil // timeout
    }
    if rc < 0 {
        perror("poll")
        return nil
    }

    let clientSocket: Int32 = accept(serverSocket, nil, nil)
    if clientSocket < 0 {
        perror("accept")
        return nil
    }
    return clientSocket
}

func startSocket() -> Int32 {
    guard let clientSocket: Int32 = acceptWithTimeout(serverSocket: serverSocket, timeoutMilliseconds: 10_000) else {
        log("UDS accept timed out after 10s", error: true)
        log("Unable to relay logs and detect process termination, exiting", error: true)
        exit(0)
    }
    log("UDS connection accepted")

    // Frame format: [type: UInt8][payloadLength: UInt32 LE][payload]
    var readBuffer = Data()
    var exitCode: Int32?

    while true {
        var tmp: [UInt8] = .init(repeating: 0, count: 4096)
        let bytesRead = read(clientSocket, &tmp, tmp.count)
        if bytesRead > 0 {
            readBuffer.append(contentsOf: tmp[0..<bytesRead])

            var cursor = 0
            while cursor + 5 <= readBuffer.count {
                let type = readBuffer[cursor]
                let payloadLength = Int(
                    readBuffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: cursor + 1, as: UInt32.self) }
                        .littleEndian
                )
                let frameEnd = cursor + 5 + payloadLength
                guard frameEnd <= readBuffer.count else { break }

                let payload = Data(readBuffer[cursor + 5..<frameEnd])
                cursor = frameEnd

                switch type {
                case 0xFF:
                    guard payloadLength >= MemoryLayout<Int32>.size else {
                        log("Incomplete exit code message", error: true)
                        return 1
                    }
                    var decodedExitCode: Int32 = 0
                    payload.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                        decodedExitCode = bytes.loadUnaligned(as: Int32.self)
                    }
                    exitCode = decodedExitCode

                case 0, 1:
                    guard let message = String(data: payload, encoding: .utf8) else {
                        log("Failed to decode UTF-8 message", error: true)
                        break
                    }
                    let stream: UnsafeMutablePointer<FILE> = type == 0 ? stdout : stderr
                    fputs(message, stream)
                    fflush(stream)

                default:
                    break
                }
            }

            if cursor > 0 {
                readBuffer = cursor == readBuffer.count ? Data() : Data(readBuffer[cursor...])
            }
        } else if bytesRead == 0 {
            guard let exitCode else {
                log("JVM holder terminated unexpectedly (unexpected socket EOF)", error: true)
                return 1
            }
            log("Game exited with exit code \(exitCode)")
            return exitCode
        } else {
            perror("read")
            return 1
        }
    }
}

// MARK: - Launch holder

func registerWithLaunchServices(bundleURL: URL) {
    let lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    let process = Process()
    process.executableURL = URL(fileURLWithPath: lsregister)
    process.arguments = ["-f", bundleURL.path]
    do {
        try process.run()
        process.waitUntilExit()
        log("Re-registered bundle with LaunchServices")
    } catch {
        log("lsregister failed: \(error.localizedDescription)", error: true)
    }
}

func launchHolder(retriesRemaining: Int) {
    let configuration: NSWorkspace.OpenConfiguration = .init()
    configuration.createsNewApplicationInstance = true
    configuration.activates = false
    configuration.arguments = runnerArguments

    NSWorkspace.shared.openApplication(at: appBundleURL, configuration: configuration) { application, error in
        if let error {
            let nsError = error as NSError
            log("Failed to launch holder: domain=\(nsError.domain) code=\(nsError.code) \(nsError.localizedDescription)", error: true)
            cleanup(socketPath, serverSocket)
            exit(EXIT_FAILURE)
        }
        guard let application else {
            log("openApplication reported success but returned no NSRunningApplication", error: true)
            cleanup(socketPath, serverSocket)
            exit(EXIT_FAILURE)
        }
        let pid: Int32 = application.processIdentifier
        guard pid > 0 else {
            if retriesRemaining > 0 {
                log("LaunchServices returned pid=\(pid); re-registering bundle and retrying", error: true)
                registerWithLaunchServices(bundleURL: appBundleURL)
                launchHolder(retriesRemaining: retriesRemaining - 1)
            } else {
                log("GameStub.app could not be launched. It is likely not registered with LaunchServices — run `make install` (installs to /Applications) or `make register`.", error: true)
                cleanup(socketPath, serverSocket)
                exit(EXIT_FAILURE)
            }
            return
        }
        log("Application launched successfully (pid=\(pid))")

        Task { @MainActor in
            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)

            let handler: () -> Void = {
                if application.isTerminated { return }
                kill(pid, SIGTERM)
                cleanup(socketPath, serverSocket)
                exit(0)
            }

            let term: DispatchSourceSignal = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            term.setEventHandler(handler: handler)
            term.resume()
            termSource = term

            let intr: DispatchSourceSignal = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
            intr.setEventHandler(handler: handler)
            intr.resume()
            intSource = intr
            log("SIGTERM/SIGINT handlers registered")
        }

        DispatchQueue.global(qos: .background).async {
            let exitCode = startSocket()
            DispatchQueue.main.async {
                cleanup(socketPath, serverSocket)
                exit(exitCode)
            }
        }
    }
}

var termSource: DispatchSourceSignal?
var intSource: DispatchSourceSignal?

// MARK: - Entry point

let arguments = ProcessInfo.processInfo.arguments

let executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: arguments[0])
nonisolated(unsafe) var appBundleURL = executableURL
guard FileManager.default.fileExists(atPath: appBundleURL.path) else {
    log("Executable does not exist: \(executableURL)", error: true)
    exit(EXIT_FAILURE)
}
while true {
    if appBundleURL.pathComponents.count <= 1 {
        log("App bundle not found (failed to locate a .app bundle in parent directories)", error: true)
        exit(EXIT_FAILURE)
    }
    appBundleURL = appBundleURL.deletingLastPathComponent()
    if appBundleURL.pathExtension == "app" {
        break
    }
}

// Resolve the target executable:
// - argv mode (backward-compatible): first argument is an executable path on disk.
// - config mode: first argument is NOT an executable, use config targetExecutable instead.
let passthroughArguments = Array(arguments.dropFirst())
var targetArguments = passthroughArguments
var targetExecutable: String?
if let first = passthroughArguments.first {
    if FileManager.default.isExecutableFile(atPath: first) {
        targetExecutable = first
        targetArguments = Array(passthroughArguments.dropFirst())
    } else if first.contains("/"), !first.hasPrefix("-") {
        log("Target executable not found: \(first)", error: true)
        exit(EXIT_FAILURE)
    }
}
if targetExecutable == nil, let configured = loadConfig()?.targetExecutable, !configured.isEmpty {
    targetExecutable = configured
}
guard let targetExecutable else {
    log("No target executable: pass one as the first argument (e.g. `launcher /path/to/java -version`) or set targetExecutable in \(configURL().path).", error: true)
    exit(EXIT_FAILURE)
}

let (socketPath, serverSocket) = makeServerSocket()

log("Listening for UDS connections: \(socketPath)")
listen(serverSocket, 1)

let runnerArguments: [String] = [
    "--holder",
    "--working-directory", FileManager.default.currentDirectoryPath,
    "--socket-path", socketPath,
    "--args", targetExecutable
] + targetArguments

#if DEBUG_PROCESS_LAUNCH

let process: Process = .init()
process.executableURL = appBundleURL.appending(path: "Contents/MacOS/runner")
process.arguments = runnerArguments
process.currentDirectoryURL = .init(filePath: FileManager.default.currentDirectoryPath)
try process.run()

DispatchQueue.global(qos: .background).async {
    let exitCode = startSocket()
    DispatchQueue.main.async {
        cleanup(socketPath, serverSocket)
        exit(exitCode)
    }
}

#else

launchHolder(retriesRemaining: 1)

#endif

dispatchMain()