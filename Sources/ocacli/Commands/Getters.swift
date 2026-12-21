//
// Copyright (c) 2024 PADL Software Pty Ltd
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
import SwiftOCA

struct Show: REPLCommand, REPLOptionalArguments, REPLCurrentBlockCompletable, REPLJSONDisplayable {
  static let name = ["show", "cat"]
  static let summary = "Show object properties"

  var minimumRequiredArguments: Int { 0 }

  @REPLCommandArgument
  var object: OcaRoot!

  init() {}

  static func show(
    context: Context,
    object: OcaRoot,
    property: String,
    keyPath: AnyKeyPath
  ) async throws -> (String, String?) {
    let value = try await object.getValueReplString(
      context: context,
      keyPath: keyPath
    )
    return (property, value)
  }

  static func show(
    context: Context,
    object: OcaRoot
  ) async throws {
    if Context.displaysJSON {
      let json = try await object.getJsonRepresentation(
        context: context,
        options: [.prettyPrinted, .sortedKeys],
        recursive: false
      )
      context.print(String(decoding: json, as: UTF8.self))
      return
    }

    let results = try await withThrowingTaskGroup(
      of: (String, String?).self,
      returning: [(String, String?)].self
    ) { taskGroup in
      for property in await object.allPropertyKeyPaths {
        taskGroup.addTask {
          try await show(
            context: context,
            object: object,
            property: property.key,
            keyPath: property.value
          )
        }
      }
      return try await taskGroup.collect()
    }
    for result in results.sorted(by: { $1.0 > $0.0 }) {
      context.print("\(result.0): \(result.1 ?? "null")")
    }
  }

  func execute(with context: Context) async throws {
    let object = object ?? context.currentObject
    try await Self.show(context: context, object: object)
  }
}

struct Get: REPLCommand, REPLJSONDisplayable {
  static let name = ["get"]
  static let summary = "Retrieve a property"

  @REPLCommandArgument
  var propertyName: String!

  init() {}

  func execute(with context: Context) async throws {
    guard let keyPath = context.currentObject.propertyKeyPath(for: propertyName) else {
      throw Ocp1Error.status(.parameterError)
    }

    if Context.displaysJSON {
      let object = context.currentObject
      let property = object[keyPath: keyPath] as! any OcaPropertyRepresentable
      try await context.printJSON(property.getJsonValue(
        object,
        keyPath: keyPath,
        flags: context.contextFlags.cachedPropertyResolutionFlags
      ))
      return
    }

    let value = try await context.currentObject.getValueReplString(
      context: context,
      keyPath: keyPath
    )
    context.print("\(value ?? "null")")
  }

  static func getCompletions(with context: Context, currentBuffer: String) async -> [String]? {
    context.currentObject.allPropertyKeyPathsUncached.map(\.key)
  }
}

/// Already JSON, so `| display json` changes nothing.
struct Dump: REPLCommand, REPLOptionalArguments, REPLCurrentBlockCompletable, REPLJSONDisplayable {
  static let name = ["dump"]
  static let summary = "Recursively display JSON-formatted object"

  var minimumRequiredArguments: Int { 0 }

  @REPLCommandArgument
  var object: OcaRoot!

  init() {}

  func execute(with context: Context) async throws {
    let object = object ?? context.currentObject
    let jsonResultData = try await object.getJsonRepresentation(
      context: context,
      options: .prettyPrinted
    )
    context.print(String(data: jsonResultData, encoding: .utf8)!)
  }
}
