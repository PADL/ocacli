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

import FlyingSocks
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Logging
import OcaFirmwareImageContainer
@testable import ocacli
import SwiftOCA
import SwiftOCADevice
import XCTest

/// Fetches component 1, taking its time to answer as an installation would, and can only be sent
/// any other.
private final class FetchingFirmwareManager: SwiftOCADevice.OcaFirmwareManager {
  static let fetchableComponent: OcaComponent = 1

  var fetched = [String: Data]()
  var uploaded = [OcaComponent: Data]()
  var ended = false
  private var uploading: OcaComponent?

  func reset() {
    fetched = [:]
    uploaded = [:]
    ended = false
  }

  override func startUpdateProcess(from controller: any OcaController) async throws {}

  override func beginActiveImageUpdate(
    component: OcaComponent,
    from controller: any OcaController
  ) async throws {
    uploading = component
  }

  override func addImageData(
    id: OcaUint32,
    imageData: OcaBlob,
    from controller: any OcaController
  ) async throws {
    uploaded[uploading!, default: Data()].append(Data(Array(imageData)))
  }

  override func verifyImage(verifyData: OcaBlob, from controller: any OcaController) async throws {}

  override func endActiveImageUpdate(from controller: any OcaController) async throws {}

  override func beginPassiveComponentUpdate(
    component: OcaComponent,
    serverAddress: OcaNetworkAddress,
    updateFileName: OcaString,
    from controller: any OcaController
  ) async throws {
    guard component == Self.fetchableComponent else { throw Ocp1Error.status(.invalidRequest) }

    let address = try Ocp1NetworkAddress(networkAddress: serverAddress)
    var url = URLComponents()
    url.scheme = "http"
    url.host = address.address
    url.port = Int(address.port)
    url.path = "/" + updateFileName
    let (data, response) = try await URLSession.shared.data(from: url.url!)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
      throw Ocp1Error.status(.deviceError)
    }
    // longer than the response timeout the client connected with
    try await Task.sleep(for: .seconds(2))
    fetched[updateFileName] = data
  }

  override func endUpdateProcess(from controller: any OcaController) async throws {
    ended = true
  }
}

final class PassiveUpdateTests: XCTestCase {
  private static let image = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

  /// There is one device to a process.
  private static let manager = Task {
    try await OcaDevice.shared.initializeDefaultObjects()
    return try await FetchingFirmwareManager(deviceDelegate: OcaDevice.shared)
  }

  private func withDevice(
    _ body: (Context, FetchingFirmwareManager) async throws -> ()
  ) async throws {
    let manager = try await Self.manager.value
    await manager.reset()

    let port = try Self.unusedPort()
    var address = try sockaddr_in.inet(ip4: "127.0.0.1", port: port)
    let endpoint = try await OcaTCPDeviceEndpoint(
      address: withUnsafeBytes(of: &address) { Data($0) },
      device: OcaDevice.shared
    )
    let endpointTask = Task { do { try await endpoint.run() } catch {} }
    defer { endpointTask.cancel() }
    try await Task.sleep(for: .milliseconds(200))

    let context = try await Context(
      deviceEndpointInfo: .tcp("127.0.0.1", port),
      contextFlags: [],
      logger: Logger(label: "test"),
      responseTimeout: .seconds(1)
    )
    try await context.changeCurrentPath(to: context.connection.resolve(
      object: OcaObjectIdentification(
        oNo: OcaFirmwareManagerONo,
        classIdentification: SwiftOCA.OcaFirmwareManager.classIdentification
      )
    ))
    do {
      try await body(context, manager)
    } catch {
      await context.finish()
      throw error
    }
    await context.finish()
  }

  private static func unusedPort() throws -> UInt16 {
    let socket = try Socket(domain: AF_INET)
    defer { try? socket.close() }
    try socket.bind(to: sockaddr_in.inet(ip4: "127.0.0.1", port: 0))
    guard case let .ip4(_, port) = try socket.sockname() else { throw Ocp1Error.notConnected }
    return port
  }

  private func run(_ arguments: [String], in context: Context) async throws {
    try await REPLCommandRegistry.shared.command(from: arguments, context: context)
      .execute(with: context)
  }

  private func withTemporaryFile(
    named name: String,
    _ data: Data,
    _ body: (URL) async throws -> ()
  ) async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent(name)
    try data.write(to: url)
    try await body(url)
  }

  func testTheDeviceFetchesAFileHoweverLongItTakesToInstall() async throws {
    // a name that has to be escaped in a URL, and would mean something in a route
    let name = "an image *:1.bin"
    try await withTemporaryFile(named: name, Self.image) { url in
      try await withDevice { context, manager in
        try await run(["serve-component-update", "1", url.path], in: context)
        let fetched = await { @OcaDevice in manager.fetched }()
        XCTAssertEqual(fetched, [name: Self.image])
        let timeout = await context.connection.options.responseTimeout
        XCTAssertEqual(timeout, .seconds(1))
      }
    }
  }

  func testARefusalIsReportedAndTheTimeoutRestored() async throws {
    try await withTemporaryFile(named: "image", Self.image) { url in
      try await withDevice { context, _ in
        do {
          try await run(["serve-component-update", "2", url.path], in: context)
          XCTFail("expected a refusal")
        } catch let Ocp1Error.status(status) {
          XCTAssertEqual(status, .invalidRequest)
        }
        let timeout = await context.connection.options.responseTimeout
        XCTAssertEqual(timeout, .seconds(1))
      }
    }
  }

  func testAContainersComponentsAreUploadedIfTheyCannotBeFetched() async throws {
    let other = Data(Self.image.reversed())
    let container = try OcaFirmwareImageContainerMemoryWriter.encode(components: [
      .init(descriptor: .init(component: 1), imageData: Array(Self.image), verifyData: [1]),
      .init(descriptor: .init(component: 2), imageData: Array(other), verifyData: [2]),
    ])
    try await withTemporaryFile(named: "test.ocafw", Data(container)) { url in
      try await withDevice { context, manager in
        try await run(
          ["update-firmware-container", url.absoluteString, "all", "passive"],
          in: context
        )
        let (fetched, uploaded, ended) = await { @OcaDevice in
          (manager.fetched, manager.uploaded, manager.ended)
        }()
        XCTAssertEqual(fetched, ["test.ocafw": Self.image])
        XCTAssertEqual(uploaded, [2: other])
        XCTAssertTrue(ended)
      }
    }
  }

  func testOnlyTheImageIsServedAndOnlyForAsLongAsItIsNeeded() async throws {
    var served: URL?
    try await PassiveImageServer.serve(
      .data(Self.image),
      fileName: "image",
      on: "127.0.0.1"
    ) { address in
      let base = URL(string: "http://\(address.address):\(address.port)")!
      served = base.appendingPathComponent("image")
      let (_, response) = try await URLSession.shared.data(from: base.appendingPathComponent("other"))
      XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
      let (data, _) = try await URLSession.shared.data(from: served!)
      XCTAssertEqual(data, Self.image)
    }
    do {
      _ = try await URLSession.shared.data(from: XCTUnwrap(served))
      XCTFail("still serving")
    } catch is URLError {}
  }

  func testContainerComponentArgument() throws {
    XCTAssertNil(try FirmwareImageContainerUpdate.parseComponent(nil))
    XCTAssertNil(try FirmwareImageContainerUpdate.parseComponent("all"))
    XCTAssertEqual(try FirmwareImageContainerUpdate.parseComponent("4"), 4)
    // too large a number used to update every component
    for argument in ["65536", "passive", ""] {
      XCTAssertThrowsError(try FirmwareImageContainerUpdate.parseComponent(argument), argument)
    }
  }

  func testAFileThatCannotBeServedIsRefusedBeforehand() {
    XCTAssertThrowsError(try ServeComponentUpdate.fileURL("/no/such/file"))
    XCTAssertThrowsError(try ServeComponentUpdate.fileURL(NSTemporaryDirectory()))
  }
}
