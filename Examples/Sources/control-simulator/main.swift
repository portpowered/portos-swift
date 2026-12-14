// Creates a simulated light, turns it on and off, reads its power attribute and deletes it.
// It touches nothing but the simulator it creates.
//
//   PORTOS_ACCESS_TOKEN=... swift run control-simulator
import Foundation
import PortOS

guard let token = ProcessInfo.processInfo.environment["PORTOS_ACCESS_TOKEN"], !token.isEmpty else {
    print("set PORTOS_ACCESS_TOKEN")
    exit(2)
}
let client = PortOSClient(token: token)

let name = "sdk-test-swift-\(UUID().uuidString.prefix(8).lowercased())"
let simulator = try await client.simulators.create(
    UpsertSimulatorRequest(deviceType: .light, name: TypeValue(type: "PLAIN", value: name)))
print("created \(name)")

func run() async throws {
    guard let endpointID = simulator.associatedEndpointId else { throw PortOSError.invalidArgument("no endpoint yet") }
    let on = try await client.control(ControlTarget(endpointID), power.turnOn(), wait: true)
    print("turn-on: \(on.status)")
    let off = try await client.control(ControlTarget(endpointID), power.turnOff(), wait: true)
    print("turn-off: \(off.status)")
    let state = try await client.readAttribute(endpointID, power.attributes.power)
    print("power: \(state?.value.rawValue ?? "unknown")")
}

do {
    try await run()
} catch {
    print("error: \(error)")
}
try await client.simulators.delete(simulator.id)
print("deleted \(name)")
