import Foundation
import Subprocess

/// A command-line tool exited unsuccessfully.
struct ToolFailure: Error, CustomStringConvertible {
    let description: String
}

/// Runs a tool found on the `PATH` (`aws`, `tar`), passing its output straight through.
func runTool(_ tool: String, _ arguments: [String], environment: [Environment.Key: String?] = [:]) async throws {
    // Flush our own output first so it stays in order with the tool's.
    fflush(nil)
    let result = try await Subprocess.run(
        .name(tool), arguments: Arguments(arguments), environment: .inherit.updating(environment),
        output: .currentStandardOutput, error: .currentStandardError
    )
    try check(result.terminationStatus, tool, arguments)
}

/// Runs a tool found on the `PATH` and returns what it wrote to standard output.
func captureTool(_ tool: String, _ arguments: [String]) async throws -> Data {
    // No limit: a bucket listing grows with the site, and a finite limit is allocated up front.
    let result = try await Subprocess.run(
        .name(tool), arguments: Arguments(arguments), output: .data(limit: .max), error: .currentStandardError
    )
    try check(result.terminationStatus, tool, arguments)
    return result.standardOutput
}

/// Subprocess reports a non-zero exit as a result rather than throwing.
private func check(_ status: TerminationStatus, _ tool: String, _ arguments: [String]) throws {
    guard status.isSuccess else {
        throw ToolFailure(description: "`\(([tool] + arguments.prefix(2)).joined(separator: " "))` failed: \(status)")
    }
}
