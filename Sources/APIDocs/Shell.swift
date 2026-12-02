import Foundation

/// Runs command-line tools (`aws`, `tar`) found on the `PATH`.
enum Shell {
    struct Failure: Error, CustomStringConvertible {
        let command: String
        let status: Int32

        var description: String { "`\(command)` exited with status \(status)" }
    }

    /// Runs a tool, passing its output straight through.
    static func run(_ tool: String, _ arguments: [String], environment: [String: String] = [:]) throws {
        _ = try launch(tool, arguments, environment: environment, capturingOutput: false)
    }

    /// Runs a tool and returns what it wrote to standard output.
    static func capture(_ tool: String, _ arguments: [String]) throws -> Data {
        try launch(tool, arguments, environment: [:], capturingOutput: true)
    }

    private static func launch(
        _ tool: String,
        _ arguments: [String],
        environment: [String: String],
        capturingOutput: Bool
    ) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [tool] + arguments
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let pipe = capturingOutput ? Pipe() : nil
        if let pipe { process.standardOutput = pipe }

        // Flush our own output first so it stays in order with the tool's.
        fflush(nil)
        try process.run()
        // Drain the pipe before waiting, or a large output would block the tool.
        let output = pipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            throw Failure(command: ([tool] + arguments.prefix(2)).joined(separator: " "), status: process.terminationStatus)
        }
        return output
    }
}
