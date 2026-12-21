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
@testable import ocacli
import XCTest

private final class Lines: @unchecked Sendable {
  var lines = [String]()
}

final class REPLPipeTests: XCTestCase {
  private static let output = """
  classID: 1.1.1.5
  enabled: true
  gain: -24.3
  label: test
  latency: null
  role: Gain
  """

  /// Runs the filters of `line`, which begins with a command, over `Self.output`.
  private func filter(_ line: String) throws -> [String] {
    let tokens = replTokenize(line).tokens
    let pipeIndex = try XCTUnwrap(tokens.firstIndex(where: \.isPipe))
    let collected = Lines()
    let pipeline = try REPLOutputPipeline(
      tokens: Array(tokens[pipeIndex...]),
      tokenOffset: pipeIndex,
      output: { collected.lines.append($0) }
    )
    try pipeline.start()
    pipeline.write(Self.output)
    pipeline.finish()
    return collected.lines
  }

  private func syntaxError(_ line: String) -> REPLSyntaxError? {
    var caught: REPLSyntaxError?
    XCTAssertThrowsError(try filter(line)) { caught = $0 as? REPLSyntaxError }
    return caught
  }

  func testAnUnquotedPipeIsAWordOfItsOwn() {
    let tokens = replTokenize("show|match gain | count").tokens
    XCTAssertEqual(tokens.map(\.value), ["show", "|", "match", "gain", "|", "count"])
    XCTAssertEqual(tokens.map(\.isPipe), [false, true, false, false, true, false])
  }

  func testAQuotedOrEscapedPipeIsPartOfAWord() {
    XCTAssertEqual(
      replTokenize(#"show | match "gain|role""#).tokens.map(\.value),
      ["show", "|", "match", "gain|role"]
    )
    XCTAssertEqual(replTokenize(#"set label a\|b"#).tokens.map(\.value), ["set", "label", "a|b"])
    XCTAssertFalse(replTokenize(#"set label a\|b"#).tokens.contains(where: \.isPipe))
    XCTAssertEqual(replEscape("a|b"), #"a\|b"#)
  }

  func testMatchAndExceptAreCaseInsensitivePatterns() throws {
    XCTAssertEqual(try filter("show | match GAIN"), ["gain: -24.3", "role: Gain"])
    XCTAssertEqual(try filter(#"show | match "^(gain|label)""#), ["gain: -24.3", "label: test"])
    XCTAssertEqual(try filter(#"show | except ": (true|null)$""#).count, 4)
  }

  func testFiltersChainInOrder() throws {
    XCTAssertEqual(try filter("show | match a | except gain | count"), ["Count: 4 lines"])
    XCTAssertEqual(try filter("show | last 2 | trim 6"), ["y: null", "Gain"])
    XCTAssertEqual(try filter("show | find label"), ["label: test", "latency: null", "role: Gain"])
  }

  func testAFilterMayBeAbbreviated() throws {
    XCTAssertEqual(try filter("show | m role | c"), ["Count: 1 line"])
    XCTAssertEqual(try filter("show | no"), Self.output.components(separatedBy: "\n"))
  }

  func testAMistakenFilterIsPointedAt() {
    XCTAssertEqual(syntaxError("show | ma x | zz")?.tokenIndex, 5)
    XCTAssertEqual(syntaxError("show | frobnicate")?.tokenIndex, 2)
    XCTAssertEqual(syntaxError("show | match")?.tokenIndex, 3)
    XCTAssertEqual(syntaxError("show |")?.tokenIndex, 2)
    XCTAssertEqual(syntaxError("show | last x")?.tokenIndex, 3)
  }

  private func pipeline(_ line: String) throws -> REPLOutputPipeline {
    let tokens = replTokenize(line).tokens
    let pipeIndex = try XCTUnwrap(tokens.firstIndex(where: \.isPipe))
    return try REPLOutputPipeline(tokens: Array(tokens[pipeIndex...]), tokenOffset: pipeIndex) { _ in }
  }

  func testDisplayJSONAsksTheCommandAndLeavesTheLinesAlone() throws {
    XCTAssertFalse(try pipeline("show | count").displaysJSON)
    XCTAssertEqual(try pipeline("show | display json").displayJSONTokenIndex, 2)
    XCTAssertEqual(try pipeline("show | m role | d j").displayJSONTokenIndex, 5)
    // display renders rather than filters, so the lines pass through untouched
    XCTAssertEqual(try filter("show | display json | match role"), ["role: Gain"])
    XCTAssertEqual(syntaxError("show | display xml")?.tokenIndex, 3)
    XCTAssertEqual(syntaxError("show | display")?.tokenIndex, 3)
    XCTAssertEqual(syntaxError("show | display json json")?.tokenIndex, 4)
  }

  func testASaveTargetIsLeftAloneUntilTheLineIsKnownToBeGood() throws {
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("ocacli-\(UUID().uuidString).txt").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    try "kept\n".write(toFile: path, atomically: true, encoding: .utf8)

    // a command that cannot display JSON is refused between parsing and start()
    _ = try pipeline("show | display json | save \(path)")
    XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "kept\n")
  }

  func testSaveMustBeLastAndWritesTheFile() throws {
    XCTAssertEqual(syntaxError("show | save /dev/null | count")?.tokenIndex, 2)

    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("ocacli-\(UUID().uuidString).txt").path
    defer { try? FileManager.default.removeItem(atPath: path) }

    XCTAssertEqual(try filter("show | match gain | save \(path)"), [])
    XCTAssertEqual(try filter("show | match role | append \(path)"), [])
    XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "gain: -24.3\nrole: Gain\nrole: Gain\n")
  }

  func testAnAbbreviationResolvesToTheOneNameItPrefixes() throws {
    let names = ["set", "set-flag", "show", "statistics"]
    XCTAssertEqual(try replResolveAbbreviation("set", among: names, tokenIndex: 0), "set")
    XCTAssertEqual(try replResolveAbbreviation("sh", among: names, tokenIndex: 0), "show")
    XCTAssertEqual(try replResolveAbbreviation("set-", among: names, tokenIndex: 0), "set-flag")
    XCTAssertNil(try replResolveAbbreviation("x", among: names, tokenIndex: 0))
    XCTAssertThrowsError(try replResolveAbbreviation("s", among: names, tokenIndex: 0))
  }
}
