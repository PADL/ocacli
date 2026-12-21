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

import Foundation

/// A mistake in what was typed, reported with a caret under the word at fault.
struct REPLSyntaxError: Error, CustomStringConvertible, LocalizedError {
  let message: String
  /// the index of the word at fault among the words of the line
  let tokenIndex: Int

  var description: String { message }
  var errorDescription: String? { description }
}

/// Resolves `word` to one of `names`, accepting any prefix that names just one of them, in the
/// manner of the JunOS CLI. An exact match wins even if it is also the prefix of another name.
/// Returns nil if nothing matches; throws if the prefix is ambiguous.
func replResolveAbbreviation(
  _ word: String,
  among names: [String],
  tokenIndex: Int,
  summary: (String) -> String? = { _ in nil }
) throws -> String? {
  if names.contains(word) { return word }
  let candidates = names.filter { $0.hasPrefix(word) }.sorted()
  guard candidates.count <= 1 else {
    let width = candidates.map(\.count).max() ?? 0
    let completions = candidates.map { name in
      if let summary = summary(name) {
        "  \(name.padding(toLength: width, withPad: " ", startingAt: 0))  \(summary)"
      } else {
        "  \(name)"
      }
    }
    throw REPLSyntaxError(
      message: "'\(word)' is ambiguous.\nPossible completions:\n" + completions
        .joined(separator: "\n"),
      tokenIndex: tokenIndex
    )
  }
  return candidates.first
}

/// A command that can render its output as JSON, for `| display json`.
protocol REPLJSONDisplayable {}

/// The filters that a command's output can be passed through, as in `show | match gain`.
enum REPLOutputFilterName: String, CaseIterable {
  case append
  case count
  case display
  case except
  case find
  case last
  case match
  case noMore = "no-more"
  case save
  case trim

  var summary: String {
    switch self {
    case .append: "Append output text to file"
    case .count: "Count occurrences"
    case .display: "Show additional kinds of information"
    case .except: "Show only text that does not match a pattern"
    case .find: "Search for first occurrence of pattern"
    case .last: "Display end of output only"
    case .match: "Show only text that matches a pattern"
    case .noMore: "Don't paginate output"
    case .save: "Save output text to file"
    case .trim: "Trim specified number of columns from start of line"
    }
  }

  static var names: [String] { allCases.map(\.rawValue) }
}

/// The filters that follow a command, through which each line it prints passes on its way to the
/// terminal or a file. A line is passed on as soon as the filters allow, so the output of a
/// command that runs until interrupted, such as `watch`, is filtered as it arrives.
final class REPLOutputPipeline: @unchecked Sendable {
  private enum Stage {
    case match(Regex<AnyRegexOutput>)
    case except(Regex<AnyRegexOutput>)
    case find(Regex<AnyRegexOutput>, found: Bool)
    case count(Int)
    case last(Int, [String])
    case trim(Int)
  }

  private let lock = NSLock()
  private var stages: [Stage]
  /// the file that `save` or `append` names, opened by `start()`
  private let target: (path: String, appending: Bool)?
  private var file: FileHandle?
  private var linesWritten = 0
  private let output: @Sendable (String) -> ()

  /// Whether the command should render its output as JSON, and where `display json` was typed,
  /// so that a command that cannot can be pointed at.
  let displayJSONTokenIndex: Int?
  var displaysJSON: Bool { displayJSONTokenIndex != nil }

  /// Parses the filters from the words of a line. `tokens` are the words that follow the
  /// command, beginning with the first pipe; `tokenOffset` is the index of that pipe among the
  /// words of the line, so that a mistake can be pointed at.
  init(
    tokens: [REPLToken],
    tokenOffset: Int,
    output: @escaping @Sendable (String) -> () = { Swift.print($0) }
  ) throws {
    var segments = [[(token: REPLToken, index: Int)]]()
    for (index, token) in tokens.enumerated() {
      if token.isPipe {
        segments.append([])
      } else {
        segments[segments.count - 1].append((token, tokenOffset + index))
      }
    }

    var stages = [Stage]()
    var target: (path: String, appending: Bool)?
    var displayJSONTokenIndex: Int?

    for (segmentIndex, segment) in segments.enumerated() {
      guard let (nameToken, nameIndex) = segment.first else {
        throw REPLSyntaxError(
          message: "syntax error, expecting <filter>.",
          tokenIndex: tokenOffset + tokens.count
        )
      }
      guard let resolvedName = try replResolveAbbreviation(
        nameToken.value,
        among: REPLOutputFilterName.names,
        tokenIndex: nameIndex,
        summary: { REPLOutputFilterName(rawValue: $0)?.summary }
      ), let name = REPLOutputFilterName(rawValue: resolvedName) else {
        throw REPLSyntaxError(message: "syntax error, expecting <filter>.", tokenIndex: nameIndex)
      }

      let arguments = segment.dropFirst()
      let argumentString = arguments.map(\.token.value).joined(separator: " ")
      let expecting = { (what: String) in
        REPLSyntaxError(
          message: "syntax error, expecting \(what).",
          tokenIndex: arguments.first?.index ?? (nameIndex + 1)
        )
      }
      let tooMany = {
        REPLSyntaxError(message: "syntax error.", tokenIndex: arguments.dropFirst().first?.index ?? nameIndex)
      }

      switch name {
      case .match, .except, .find:
        guard !arguments.isEmpty else { throw expecting("<pattern>") }
        let regex: Regex<AnyRegexOutput>
        do {
          regex = try Regex(argumentString).ignoresCase()
        } catch {
          throw REPLSyntaxError(message: "invalid pattern: \(error)", tokenIndex: arguments.first!.index)
        }
        switch name {
        case .match: stages.append(.match(regex))
        case .except: stages.append(.except(regex))
        default: stages.append(.find(regex, found: false))
        }
      case .count:
        guard arguments.isEmpty else { throw expecting("<filter>") }
        stages.append(.count(0))
      case .last:
        guard arguments.count <= 1 else { throw tooMany() }
        let lines: Int
        if let argument = arguments.first {
          guard let count = Int(argument.token.value), count > 0 else { throw expecting("<number>") }
          lines = count
        } else {
          lines = 10
        }
        stages.append(.last(lines, []))
      case .trim:
        guard arguments.count == 1 else {
          throw arguments.isEmpty ? expecting("<number>") : tooMany()
        }
        guard let columns = Int(arguments.first!.token.value), columns >= 0 else {
          throw expecting("<number>")
        }
        stages.append(.trim(columns))
      case .display:
        // the command renders differently, rather than its output being filtered; the other
        // filters still work on the lines it prints, as in JunOS
        guard let argument = arguments.first,
              (try? replResolveAbbreviation(
                argument.token.value,
                among: ["json"],
                tokenIndex: argument.index
              )) == "json"
        else { throw expecting("json") }
        guard arguments.count == 1 else { throw tooMany() }
        displayJSONTokenIndex = nameIndex
      case .noMore:
        // there is no pager, so there is nothing to stop: accepted for familiarity
        guard arguments.isEmpty else { throw expecting("<filter>") }
      case .save, .append:
        guard !arguments.isEmpty else { throw expecting("<filename>") }
        guard segmentIndex == segments.count - 1 else {
          throw REPLSyntaxError(
            message: "syntax error, '\(name.rawValue)' must be the last filter.",
            tokenIndex: nameIndex
          )
        }
        let path = (argumentString as NSString).expandingTildeInPath
        target = (path, name == .append)
      }
    }

    self.stages = stages
    self.displayJSONTokenIndex = displayJSONTokenIndex
    self.target = target
    self.output = output
  }

  private static func open(path: String, appending: Bool) throws -> FileHandle {
    let fileManager = FileManager.default
    if !appending || !fileManager.fileExists(atPath: path) {
      guard fileManager.createFile(atPath: path, contents: nil) else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
      }
    }
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    if appending { try handle.seekToEnd() }
    return handle
  }

  /// Opens the file that `save` or `append` names, if there is one. It is opened only once the
  /// line is known to be good, so that a mistake leaves the file as it was.
  func start() throws {
    guard let target, file == nil else { return }
    file = try Self.open(path: target.path, appending: target.appending)
  }

  /// Passes text, which may hold several lines, through the filters.
  func write(_ text: String) {
    lock.lock()
    defer { lock.unlock() }
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      push(String(line), from: 0)
    }
  }

  /// Flushes the filters that hold lines back until the output is complete, such as `count`
  /// and `last`, and closes any file being written.
  func finish() {
    lock.lock()
    defer { lock.unlock() }
    for index in stages.indices {
      switch stages[index] {
      case let .count(count):
        push("Count: \(count) line\(count == 1 ? "" : "s")", from: index + 1)
      case let .last(_, lines):
        for line in lines {
          push(line, from: index + 1)
        }
      default:
        break
      }
    }
    if let file, let target {
      try? file.close()
      self.file = nil
      Swift.print("Wrote \(linesWritten) line\(linesWritten == 1 ? "" : "s") of output to '\(target.path)'")
    }
  }

  private func push(_ line: String, from stageIndex: Int) {
    var line = line
    for index in stages.indices.dropFirst(stageIndex) {
      switch stages[index] {
      case let .match(regex):
        guard line.firstMatch(of: regex) != nil else { return }
      case let .except(regex):
        guard line.firstMatch(of: regex) == nil else { return }
      case let .find(regex, found):
        if !found {
          guard line.firstMatch(of: regex) != nil else { return }
          stages[index] = .find(regex, found: true)
        }
      case let .count(count):
        stages[index] = .count(count + 1)
        return
      case let .last(count, lines):
        stages[index] = .last(count, Array((lines + [line]).suffix(count)))
        return
      case let .trim(columns):
        line = String(line.dropFirst(columns))
      }
    }
    emit(line)
  }

  private func emit(_ line: String) {
    if let file {
      file.write(Data((line + "\n").utf8))
      linesWritten += 1
    } else {
      output(line)
    }
  }
}
