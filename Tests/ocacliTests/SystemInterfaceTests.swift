//
// Copyright (c) 2026 PADL Software Pty Ltd
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//  http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//

import Foundation
@testable import ocacli
import SwiftOCA
import XCTest

final class SystemInterfaceTests: XCTestCase {
  private func descriptor(_ base64: String) throws -> OcaNetworkSystemInterfaceDescriptor {
    try OcaBlob([UInt8](XCTUnwrap(Data(base64Encoded: base64))))
  }

  func testADescriptorIsDecoded() throws {
    let wired = try SystemInterfaceDescription(descriptor(
      "AC8AAQACcjEAAAACGAAAAA0xOTguNTEuMTAwLjUzAAABAAAAAAAPQkAAAgBeAFMBAQAOAAoxOTIuMC4yLjEy/eg="
    ))
    XCTAssertEqual(
      wired.replLine,
      "2\t192.0.2.12/24\tport=65000\tlink=up\tspeed=1Gbps\tmac=02:00:5e:00:53:01\t" +
        "type=ethernetWired\tconfig=unknown\tdns=198.51.100.53\thostname=r1"
    )
    XCTAssertEqual(wired.jsonObject["Address"] as? String, "192.0.2.12")
    XCTAssertTrue(JSONSerialization.isValidJSONObject(wired.jsonObject))

    // no gateway, DNS servers or domain
    let linkLocal = try SystemInterfaceDescription(descriptor(
      "ACIAAQACcjEAAAAFEAAAAAAAAAEAAAAAAJiWgAACAF4AUwIBAA8ACzE2OS4yNTQuMS4y/eg="
    ))
    XCTAssertEqual(
      linkLocal.replLine,
      "5\t169.254.1.2/16\tport=65000\tlink=up\tspeed=10Gbps\tmac=02:00:5e:00:53:02\t" +
        "type=ethernetWired\tconfig=unknown\thostname=r1"
    )
  }

  func testADescriptorInAnotherFormatIsShownAsHex() {
    for bytes: [UInt8] in [[], [0x00, 0x2D, 0x01], [0x00, 0x00, 0x00, 0x00]] {
      let description = SystemInterfaceDescription(OcaBlob(bytes))
      XCTAssertEqual(
        description.replLine,
        "unrecognized descriptor: 0x" + Data(bytes).hexString
      )
      XCTAssertTrue(JSONSerialization.isValidJSONObject(description.jsonObject))
    }
  }
}
