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

private let dumpActionObjectsKey = "ActionObjects"
private let dumpObjectNumberKey = "ONo"

/// Transforms the elements concurrently, at most `maxConcurrentTasks` at a time, keeping
/// their order.
func boundedConcurrentMap<Element: Sendable, Value: Sendable>(
  _ elements: [Element],
  maxConcurrentTasks: Int = 8,
  _ transform: @Sendable @escaping (Element) async -> Value
) async -> [Value] {
  let concurrency = max(1, maxConcurrentTasks)

  return await withTaskGroup(of: (Int, Value).self, returning: [Value].self) { taskGroup in
    var iterator = elements.enumerated().makeIterator()
    var results = [Value?](repeating: nil, count: elements.count)

    for _ in 0..<min(concurrency, elements.count) {
      guard let (index, element) = iterator.next() else { break }
      taskGroup.addTask {
        await (index, transform(element))
      }
    }

    while let (index, value) = await taskGroup.next() {
      results[index] = value

      if let (nextIndex, nextElement) = iterator.next() {
        taskGroup.addTask {
          await (nextIndex, transform(nextElement))
        }
      }
    }

    return results.compactMap { $0 }
  }
}

@OcaConnectionActor
extension OcaBlock {
  /// The roles of every action object, or nil if any of them is missing from the cache.
  ///
  /// Unlike `cachedActionObjectRoles` this will not answer with a part of the block: a caller
  /// listing what is in a block would otherwise be told about whichever objects happen to have
  /// been resolved, and take that for all of them.
  var completeCachedActionObjectRoles: [(OcaRoot, OcaString)]? {
    get async throws {
      guard let actionObjects = try? actionObjects.asOptionalResult().get(),
            let roles = try? await cachedActionObjectRoles,
            roles.count == actionObjects.count
      else {
        return nil
      }

      return roles
    }
  }

  var cachedActionObjectRoles: [(OcaRoot, OcaString)] {
    get async throws {
      guard let actionObjects = try? actionObjects.asOptionalResult().get() else {
        throw Ocp1Error.noInitialValue
      }

      return actionObjects.compactMap { actionObject in
        guard let object = connectionDelegate?.resolve(cachedObject: actionObject.oNo),
              let role = try? object.role.asOptionalResult().get()
        else {
          return nil
        }

        return (object, role)
      }
    }
  }
}

@OcaConnectionActor
extension OcaRoot {
  private func getDumpPropertyJsonObject(context: Context) async -> [String: any Sendable] {
    let flags = context.contextFlags.cachedPropertyResolutionFlags
    let properties = await Array(allPropertyKeyPaths)
    let propertyEntries = await boundedConcurrentMap(properties) { propertyEntry in
      let property = self[keyPath: propertyEntry.value] as! any OcaPropertyRepresentable
      return await (try? property.getJsonValue(self, keyPath: propertyEntry.value, flags: flags)) ??
        [:]
    }

    return propertyEntries.reduce(into: [String: any Sendable]()) { result, value in
      result.merge(value) { _, new in new }
    }
  }

  /// Every property's getter response, as the device wrote it, under the property's name.
  ///
  /// OCP.2 responses are JSON with the device's own member names, so taking them verbatim
  /// shows what the device said rather than what the class model can decode: a member our
  /// datatype does not have survives, under the spelling the device used for it.
  ///
  /// The responses are keyed by property rather than merged, as their members are named for
  /// the getter's parameters and not for the property: `GetActionObjects` and
  /// `GetDatasetObjects` both answer `Objects`, and `GetMostRecentParamDatasetONo` answers
  /// `ONo`, which would stand in for the object's own.
  private func getRawDumpPropertyJsonObject() async -> [String: any Sendable] {
    let properties = await Array(allPropertyKeyPaths)
    let responses = await boundedConcurrentMap(properties) { propertyEntry -> (String, any Sendable)? in
      // a property without a getter, or one the device refuses, contributes nothing
      guard let parameters = try? await self
        .getPropertyResponseParameters(keyPath: propertyEntry.value),
        let object = parameters.ocp2Parameters
      else {
        return nil
      }

      // a lone parameter is the property's value; a getter answering with several (a bounded
      // property's value and its limits) keeps them together as the device sent them
      let value: any Sendable = if object.count == 1, let member = object.first {
        member.value
      } else {
        object
      }
      return (self.jsonPropertyName(keyPath: propertyEntry.value), value)
    }

    var jsonObject = [String: any Sendable]()
    for case let (name, value)? in responses {
      jsonObject[name] = value
    }

    // the object number is ours, but the class is the device's answer, which can name a
    // subclass we do not model (and whose extra properties we cannot ask for); both go in
    // last, so that nothing a getter answered can take their place
    await jsonObject.merge(getRawClassIdentification()) { _, new in new }
    jsonObject[dumpObjectNumberKey] = objectNumber.rawValue

    return jsonObject
  }

  /// The device's own `GetClassIdentification` response, or nothing if it will not answer.
  private func getRawClassIdentification() async -> [String: any Sendable] {
    guard let response = try? await sendCommandRrq(
      methodID: OcaMethodID("1.1"),
      parameters: OcaParameters()
    ), response.statusCode == .ok,
    let object = response.parameters.ocp2Parameters
    else {
      return [:]
    }
    return object
  }

  private func getRawDumpJsonObject(context: Context, recursive: Bool) async -> [String: any Sendable] {
    // a matrix's members are assembled from GetMembers rather than returned by a property
    // getter, so a matrix is dumped through the class model whatever the protocol
    if self is OcaMatrix {
      return await getDumpJsonObject(context: context, recursive: recursive)
    }

    var jsonObject = await getRawDumpPropertyJsonObject()

    guard recursive, let block = self as? OcaBlock else {
      return jsonObject
    }

    // a dump is recursive, so the children's dumps take the place of the device's member
    // list, which stays as it was sent if they cannot be resolved
    if let members = try? await block.resolveActionObjects() {
      jsonObject[dumpActionObjectsKey] = await boundedConcurrentMap(members) { member in
        await member.getRawDumpJsonObject(context: context, recursive: true)
      }
    }

    return jsonObject
  }

  private func getDumpJsonObject(context: Context, recursive: Bool) async -> [String: any Sendable] {
    if recursive, let matrix = self as? OcaMatrix {
      return await matrix.getJsonValue(flags: context.contextFlags.cachedPropertyResolutionFlags)
    }

    var jsonObject = await getDumpPropertyJsonObject(context: context)

    guard recursive, let block = self as? OcaBlock else {
      return jsonObject
    }

    jsonObject.removeValue(forKey: dumpActionObjectsKey)

    if let members = try? await block.resolveActionObjects() {
      jsonObject[dumpActionObjectsKey] = await boundedConcurrentMap(members) { member in
        await member.getDumpJsonObject(context: context, recursive: true)
      }
    }

    return jsonObject
  }

  /// The object as JSON: its properties and, if `recursive`, the objects in it, in turn.
  func getJsonRepresentation(
    context: Context,
    options: JSONSerialization.WritingOptions,
    recursive: Bool = true
  ) async throws -> Data {
    // on OCP.2 the device speaks JSON itself, so dump what it sent rather than what the
    // class model could decode and re-encode
    let jsonObject = if context.connection.controlProtocol == .ocp2 {
      await getRawDumpJsonObject(context: context, recursive: recursive)
    } else {
      await getDumpJsonObject(context: context, recursive: recursive)
    }
    #if canImport(Darwin)
    // an invalid value aborts inside Darwin's NSJSONSerialization rather than
    // throwing as corelibs does, so refuse it here — naming the offenders,
    // which the ObjC exception would not have done either
    guard JSONSerialization.isValidJSONObject(jsonObject) else {
      throw JsonRepresentationError(offendingPaths: invalidJsonPaths(in: jsonObject))
    }
    #endif
    return try JSONSerialization.data(withJSONObject: jsonObject, options: options)
  }
}

#if canImport(Darwin)
/// The key paths of values `JSONSerialization` cannot represent: non-finite
/// numbers, or types outside the JSON model.
private func invalidJsonPaths(in value: Any, at path: String = "") -> [String] {
  switch value {
  case let dictionary as [String: Any]:
    dictionary.flatMap { invalidJsonPaths(in: $0.value, at: "\(path)/\($0.key)") }
  case let array as [Any]:
    array.enumerated().flatMap { invalidJsonPaths(in: $0.element, at: "\(path)[\($0.offset)]") }
  case let number as NSNumber:
    number.doubleValue.isFinite ? [] : [path]
  case is String, is NSNull:
    []
  default:
    [path]
  }
}

private struct JsonRepresentationError: Error, CustomStringConvertible {
  let offendingPaths: [String]

  var description: String {
    if offendingPaths.isEmpty {
      "object has one or more values that cannot be represented in JSON"
    } else {
      "values cannot be represented in JSON at: " + offendingPaths.joined(separator: ", ")
    }
  }
}
#endif

let ocaPathSeparator: Character = "/"

func pathComponentsToPathString(
  _ path: OcaNamePath,
  absolute: Bool = true
) -> String {
  (absolute ? String(ocaPathSeparator) : "") + path
    .joined(separator: String(ocaPathSeparator))
}

extension [String] {
  var pathString: String {
    pathComponentsToPathString(self)
  }
}

let ocaOrphanPathPrefix: Character = "["
let ocaOrphanPathSuffix: Character = "]"

extension String {
  /// The name of an object without an owner, which is not in the block tree, so has no
  /// role path.
  var orphanPathString: String {
    String(ocaOrphanPathPrefix) + self + String(ocaOrphanPathSuffix)
  }

  /// The role of the object named by `[Role]`, or nil if this does not have that form.
  var orphanRole: String? {
    guard count > 2, first == ocaOrphanPathPrefix, last == ocaOrphanPathSuffix else {
      return nil
    }
    return String(dropFirst().dropLast())
  }

  /// Splits a role path into its components and a flag indicating whether it is absolute.
  /// Empty components are elided, so that leading, trailing and repeated separators are all
  /// tolerated (`/Foo/Bar/` resolves the same object as `/Foo/Bar`).
  var pathComponents: ([String], Bool) {
    let absolute = first == ocaPathSeparator
    let namePath = OcaNamePath(
      components(separatedBy: String(ocaPathSeparator))
        .filter { !$0.isEmpty }
    )
    return (namePath, absolute)
  }
}
