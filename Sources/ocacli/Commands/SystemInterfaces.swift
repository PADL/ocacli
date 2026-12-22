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
@_spi(SwiftOCAPrivate) import SwiftOCA

/// A system interface descriptor, decoded for display. The format of a descriptor depends on the
/// type of the network, so one that is not in the AES70-3-2018 clause 5.6.4 format is kept as is.
enum SystemInterfaceDescription {
  case decoded(Ocp1SystemInterfaceParameters, Ocp1NetworkAddress)
  case opaque(OcaNetworkSystemInterfaceDescriptor)

  init(_ descriptor: OcaNetworkSystemInterfaceDescriptor) {
    do {
      let decoded = try descriptor.decode(Ocp1NetworkSystemInterfaceDescriptor.self)
      self = try .decoded(decoded.parameters, decoded.networkAddress)
    } catch {
      self = .opaque(descriptor)
    }
  }

  private static func macAddressString(_ mac: Ocp1SystemInterfaceParameters.EUI48) -> String {
    [mac.0, mac.1, mac.2, mac.3, mac.4, mac.5]
      .map { String(format: "%02x", Int($0)) }
      .joined(separator: ":")
  }

  /// `adapterSpeed` is in kbps.
  private static func speedString(_ kbps: OcaUint64) -> String {
    for (unit, divisor) in [("Gbps", OcaUint64(1_000_000)), ("Mbps", 1000)]
      where kbps >= divisor && kbps.isMultiple(of: divisor)
    {
      return "\(kbps / divisor)\(unit)"
    }
    return "\(kbps)kbps"
  }

  /// One line, so that it can be filtered; names that the device left empty are omitted.
  var replLine: String {
    switch self {
    case let .decoded(parameters, address):
      var fields = [
        "\(parameters.interfaceIndex)",
        "\(address.address)/\(parameters.subnetMaskLength)",
        "port=\(address.port)",
        "link=\(parameters.linkUp ? "up" : "down")",
        "speed=\(Self.speedString(parameters.adapterSpeed))",
        "mac=\(Self.macAddressString(parameters.macAddress))",
        "type=\(parameters.linkType)",
        "config=\(parameters.parametersType)",
      ]
      for (name, value) in [
        ("gateway", parameters.defaultGateway),
        ("dns", parameters.dnsServers),
        ("domain", parameters.dnsDomainName),
        ("hostname", parameters.hostname),
      ] where !value.isEmpty {
        fields.append("\(name)=\(value)")
      }
      return fields.joined(separator: "\t")
    case let .opaque(descriptor):
      return "unrecognized descriptor: 0x\(Data([UInt8](descriptor)).hexString)"
    }
  }

  var jsonObject: [String: any Sendable] {
    switch self {
    case let .decoded(parameters, address):
      [
        "Version": parameters.version,
        "Hostname": parameters.hostname,
        "InterfaceIndex": parameters.interfaceIndex,
        "SubnetMaskLength": parameters.subnetMaskLength,
        "DefaultGateway": parameters.defaultGateway,
        "DNSServers": parameters.dnsServers,
        "DNSDomainName": parameters.dnsDomainName,
        "LinkUp": parameters.linkUp,
        "AdapterSpeed": parameters.adapterSpeed,
        "ParametersType": String(describing: parameters.parametersType),
        "MACAddress": Self.macAddressString(parameters.macAddress),
        "LinkType": String(describing: parameters.linkType),
        "Address": address.address,
        "Port": address.port,
      ]
    case let .opaque(descriptor):
      ["Descriptor": Data([UInt8](descriptor)).base64EncodedString()]
    }
  }
}

struct GetSystemInterfaces: REPLCommand, REPLClassSpecificCommand, REPLJSONDisplayable {
  static let name = ["get-system-interfaces", "system-interfaces"]
  static let summary = "Show the system interfaces used by a network, decoded"

  static var supportedClasses: [OcaClassIdentification] {
    [OcaApplicationNetwork.classIdentification]
  }

  init() {}

  func execute(with context: Context) async throws {
    let network = context.currentObject as! OcaApplicationNetwork
    let interfaces = try await network.$systemInterfaces._getValue(
      network,
      flags: context.contextFlags.propertyResolutionFlags
    ).map { SystemInterfaceDescription($0) }

    if Context.displaysJSON {
      try context.printJSON(interfaces.map(\.jsonObject))
      return
    }
    for interface in interfaces {
      context.print(interface.replLine)
    }
  }

  static func getCompletions(with context: Context, currentBuffer: String) async -> [String]? {
    nil
  }
}
