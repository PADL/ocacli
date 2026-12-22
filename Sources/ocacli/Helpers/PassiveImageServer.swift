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

import FlyingFox
import FlyingSocks
import Foundation
import SwiftOCA
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Images are only served over IPv4, which any device can be expected to fetch from.
struct NoIPv4LocalAddress: LocalizedError, CustomStringConvertible {
  var description: String {
    "a passive update needs an IPv4 connection to the device, to serve the image from"
  }

  var errorDescription: String? { description }
}

/// Serves one firmware image over HTTP, for a device to fetch in a passive update.
enum PassiveImageServer {
  enum Image: Sendable {
    case data(Data)
    /// streamed from disk, rather than read into memory
    case file(URL)
  }

  /// Serves `image` as `/fileName` on a port of `address` chosen by the system, for as long as
  /// `body`, which is given the address, runs.
  static func serve<T>(
    _ image: Image,
    fileName: String,
    on address: String,
    _ body: (Ocp1NetworkAddress) async throws -> T
  ) async throws -> T {
    // bound to the address the device already knows us by, and not to every interface
    let server = try HTTPServer(
      address: sockaddr_in.inet(ip4: address, port: 0),
      logger: .disabled,
      handler: ImageHandler(image: image, path: "/" + fileName)
    )
    let task = Task { try await server.run() }

    do {
      try await server.waitUntilListening()
      guard case let .ip4(_, port) = await server.listeningAddress else {
        throw Ocp1Error.status(.processingFailed)
      }
      let result = try await body(Ocp1NetworkAddress(address: address, port: port))
      await server.stop()
      return result
    } catch {
      await server.stop()
      task.cancel()
      throw error
    }
  }

  private struct ImageHandler: HTTPHandler {
    let image: Image
    let path: String

    func handleRequest(_ request: HTTPRequest) async throws -> HTTPResponse {
      guard request.path == path else { return HTTPResponse(statusCode: .notFound) }
      guard request.method == .GET || request.method == .HEAD else {
        return HTTPResponse(statusCode: .methodNotAllowed)
      }

      switch image {
      case let .data(data):
        return HTTPResponse(
          statusCode: .ok,
          headers: [.contentType: "application/octet-stream"],
          body: data
        )
      case let .file(url):
        return try await FileHTTPHandler(path: url, contentType: "application/octet-stream")
          .handleRequest(request)
      }
    }
  }
}

extension Context {
  /// The device answers only once it has fetched and installed the image, which can take
  /// minutes.
  private static let passiveUpdateTimeout = Duration.seconds(600)

  /// Our IPv4 address on the connection to the device, which is one it can reach us at.
  private var localIPv4Address: String {
    get async throws {
      guard let data = await connection.localAddress,
            let address = try? data.withUnsafeBytes({
              try Ocp1NetworkAddress(
                $0.baseAddress!.assumingMemoryBound(to: sockaddr.self),
                length: socklen_t($0.count)
              )
            }).address,
            (try? sockaddr_in.inet(ip4: address, port: 0)) != nil
      else { throw NoIPv4LocalAddress() }
      return address
    }
  }

  /// Has the device update `component` by fetching `image` from us.
  func updatePassively(
    component: OcaComponent,
    of firmwareManager: OcaFirmwareManager,
    from image: PassiveImageServer.Image,
    fileName: String
  ) async throws {
    let localAddress = try await localIPv4Address
    try await PassiveImageServer.serve(image, fileName: fileName, on: localAddress) { address in
      logger.info("serving \(fileName) for component \(component) on \(address.address):\(address.port)")
      try await withResponseTimeout(atLeast: Self.passiveUpdateTimeout) {
        try await firmwareManager.beginPassiveComponentUpdate(
          component: component,
          serverAddress: address.networkAddress,
          updateFileName: fileName
        )
      }
    }
  }

  private func withResponseTimeout(
    atLeast timeout: Duration,
    _ body: () async throws -> ()
  ) async throws {
    let options = await connection.options
    // zero is no timeout at all
    guard options.responseTimeout > .zero, options.responseTimeout < timeout else {
      return try await body()
    }

    try await connection.set(options: options.with(responseTimeout: timeout))
    do {
      try await body()
    } catch {
      try? await connection.set(options: options)
      throw error
    }
    try await connection.set(options: options)
  }
}

private extension OcaConnectionOptions {
  func with(responseTimeout: Duration) -> Self {
    Self(
      flags: flags,
      connectionTimeout: connectionTimeout,
      responseTimeout: responseTimeout,
      reconnectMaxTries: reconnectMaxTries,
      reconnectPauseInterval: reconnectPauseInterval,
      reconnectExponentialBackoffThreshold: reconnectExponentialBackoffThreshold,
      batchingOptions: batchingOptions,
      controlProtocol: controlProtocol,
      maximumPduSize: maximumPduSize,
      heartbeatTime: heartbeatTime
    )
  }
}
