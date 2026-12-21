//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the License);
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an 'AS IS' BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import AsyncLineReader
import Foundation
@_spi(SwiftOCAPrivate) import SwiftOCA

/// Runs commands against a connected device, either read from the keyboard or taken from the
/// command line.
final class Session {
  private let context: Context
  private let commands = REPLCommandRegistry.shared
  private let lineReader = AsyncLineReader.LineReader()

  /// The terminal as it was before the line editor touched it, so that it can be put back if the
  /// session ends somewhere the editor's own tidying up does not run.
  private static let savedTerminalSettings = Terminal.standard.settings

  /// The prompt, the line being typed, and a bracket under the cursor.
  private static let style = Style.attributes(
    prompt: TextAttributes(.green, bold: true),
    input: TextAttributes(.blue),
    matchingBracket: TextAttributes(.red, bold: true)
  )

  init(context: Context) {
    self.context = context
    _ = Self.savedTerminalSettings
    // a command may be interrupted from the keyboard whenever there is one; the reader does
    // nothing when standard input is not a terminal
    context.lineReader = lineReader
    monitorConnectionState()
  }

  /// Reads and executes commands until the user exits. Completions and commands are awaited on
  /// the same task as the reader, so a command can take as long as it likes without a thread
  /// being parked on its behalf.
  func runInteractively() async {
    await prepareLineReader()
    let deviceName = await fetchDeviceName()

    while true {
      let prompt = if let deviceName {
        "\(deviceName):\(context.currentPathString)> "
      } else {
        "\(context.currentPathString)> "
      }
      var line: String
      do {
        line = try await lineReader.readLine(prompt: prompt)
      } catch LineReaderError.interrupted, LineReaderError.endOfFile {
        return
      } catch is CancellationError {
        return
      } catch {
        context.print(error)
        continue
      }

      let typed = line
      do {
        guard let expanded = try await expandHistory(line) else { continue }
        line = expanded
      } catch {
        context.print(error)
        continue
      }

      // a recalled line is echoed from the first column, not typed after the prompt
      await execute(line: line, caretColumn: line == typed ? prompt.count : 0)
    }
  }

  /// Executes the commands given on the command line, stopping at the first that fails. Returns
  /// whether they all succeeded, so that the exit status can say so.
  func run(_ commandsToExecute: [String]) async -> Bool {
    for commandToExecute in commandsToExecute {
      guard await execute(line: commandToExecute, caretColumn: nil) else { return false }
    }

    return true
  }

  /// Executes a line, printing any error. A syntax error is shown with a caret under the word at
  /// fault: beneath the line as typed after a prompt `caretColumn` wide, or else beneath a copy
  /// of the line. Returns whether the line succeeded.
  @discardableResult
  private func execute(line: String, caretColumn: Int?) async -> Bool {
    let tokens = replTokenize(line).tokens
    guard !tokens.isEmpty else { return true }

    do {
      try await execute(tokens: tokens)
      return true
    } catch let error as REPLSyntaxError {
      let offset = error.tokenIndex < tokens.count
        ? line.distance(from: line.startIndex, to: tokens[error.tokenIndex].start)
        : line.count
      if caretColumn == nil { context.print(line) }
      context.print(String(repeating: " ", count: (caretColumn ?? 0) + offset) + "^")
      context.print(error)
    } catch {
      context.print(error)
    }
    return false
  }

  /// Executes a command, passing its output through any filters that follow it.
  private func execute(tokens: [REPLToken]) async throws {
    let pipeIndex = tokens.firstIndex(where: \.isPipe)
    let commandTokens = tokens[..<(pipeIndex ?? tokens.endIndex)].map(\.value)

    guard !commandTokens.isEmpty else {
      throw REPLSyntaxError(message: "syntax error, expecting <command>.", tokenIndex: 0)
    }
    // the command is parsed before the filters, so that a mistake in it leaves no file behind
    let command = try await command(from: commandTokens)
    guard let pipeIndex else {
      try await command.execute(with: context)
      return
    }

    let pipeline = try REPLOutputPipeline(
      tokens: Array(tokens[pipeIndex...]),
      tokenOffset: pipeIndex
    )
    if let tokenIndex = pipeline.displayJSONTokenIndex, !(command is REPLJSONDisplayable) {
      throw REPLSyntaxError(
        message: "'\(type(of: command).name[0])' cannot display JSON.",
        tokenIndex: tokenIndex
      )
    }
    try pipeline.start()
    // what a command printed before it failed is still passed on
    defer { pipeline.finish() }
    try await Context.$outputPipeline.withValue(pipeline) {
      try await command.execute(with: context)
    }
  }

  struct HistoryError: Error, CustomStringConvertible, LocalizedError {
    let event: String
    var description: String { "\(event): event not found" }
    var errorDescription: String? { description }
  }

  /// Expands `!!`, `!n`, `!-n` and `!prefix` to an earlier line, which replaces the reference in
  /// the history and is echoed so that it can be seen what is being run. Returns nil if there
  /// is nothing to run.
  private func expandHistory(_ line: String) async throws -> String? {
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    guard trimmed.hasPrefix("!"), trimmed.count > 1 else { return line }

    var entries = await lineReader.historyEntries
    // the line just read has been added already, unless it repeats the line before it
    if entries.last == trimmed { entries.removeLast() }

    let event = String(trimmed.dropFirst())
    let expanded: String? = if event == "!" {
      entries.last
    } else if let number = Int(event) {
      if number > 0, number <= entries.count {
        entries[number - 1]
      } else if number < 0, -number <= entries.count {
        entries[entries.count + number]
      } else {
        nil
      }
    } else {
      entries.last { $0.hasPrefix(event) }
    }

    guard let expanded else {
      await lineReader.replaceHistory(with: entries)
      throw HistoryError(event: trimmed)
    }
    await lineReader.replaceHistory(with: entries + [expanded])
    context.print(expanded)
    return expanded
  }

  /// The device's name, to show in the prompt, or nil if it has none or cannot be asked.
  private func fetchDeviceName() async -> String? {
    guard await context.connection.isConnected else { return nil }
    let deviceManager = await context.connection.deviceManager
    guard let name = try? await deviceManager.$deviceName._getValue(deviceManager, flags: []),
          !name.isEmpty
    else { return nil }
    return name
  }

  func finish() async {
    await context.finish()
  }

  private func prepareLineReader() async {
    await lineReader.setStyle(Self.style)
    await lineReader.setMaximumLineLength(200)
    await lineReader.setCompletionHandler { [commands, weak context] line, cursor in
      guard let context else { return [] }
      return await Self.completions(within: Self.completionTimeout) {
        await commands.getCompletions(from: line, cursor: cursor, context: context)
      }
    }
  }

  /// Resolving a path can take as long as the device does to answer, and the line editor reads
  /// no keys whilst it waits — with the terminal in raw mode, not even Ctrl-C. Rather than let a
  /// device that has stopped answering freeze the prompt, give up and offer nothing.
  private static let completionTimeout = Duration.seconds(2)

  private static func completions(
    within timeout: Duration,
    _ resolve: @escaping @Sendable () async -> [Completion]
  ) async -> [Completion] {
    await withTaskGroup(of: [Completion]?.self) { group in
      group.addTask { await resolve() }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first ?? []
    }
  }

  /// Parses a command, checking that it can be run now.
  private func command(from tokens: [String]) async throws -> REPLCommand {
    let command = try await commands.command(
      from: tokens,
      context: context
    )
    if await context.connection.isConnected == false && command
      .isUsableWhenDisconnected == false
    {
      throw Ocp1Error.notConnected
    }
    return command
  }

  private func monitorConnectionState() {
    guard !context.contextFlags.contains(.automaticReconnect) else { return }
    let context = context
    Task {
      for try await connectionState in await context.connection.connectionState {
        if connectionState == .connectionTimedOut ||
          connectionState == .connectionFailed
        {
          Self.resetTerminal()
          context.print(Ocp1Error.notConnected)
          exit(2)
        }
      }
    }
  }

  private static func resetTerminal() {
    guard let savedTerminalSettings else { return }
    Terminal.standard.restore(savedTerminalSettings)
  }
}
