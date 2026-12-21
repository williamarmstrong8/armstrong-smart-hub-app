import Foundation

/// Runs the command line tools the dashboard reads from (git, claude, the finance ledger).
enum Shell {
    static let home = FileManager.default.homeDirectoryForCurrentUser

    /// Apps opened from Finder get a bare PATH, and a copy started from inside Claude Code
    /// inherits its session variables: neither should reach the tools.
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("CLAUDE") }
        env["PATH"] = "\(home.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return env
    }

    /// Runs a tool to the end and returns what it printed, or nil if it failed or ran past `timeout`.
    static func output(_ tool: String, _ args: [String], in directory: URL? = nil, timeout: TimeInterval = 15) async -> String? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = args
                process.currentDirectoryURL = directory
                process.environment = environment
                process.standardInput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                let pipe = Pipe()
                process.standardOutput = pipe
                do { try process.run() } catch { return done.resume(returning: nil) }
                let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                watchdog.cancel()
                done.resume(returning: process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
            }
        }
    }

    /// The first of these that exists and can run.
    static func find(_ paths: [String]) -> String? {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
