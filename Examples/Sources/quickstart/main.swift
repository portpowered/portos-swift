import Foundation
import PortOS

let client = PortOSClient(token: ProcessInfo.processInfo.environment["PORTOS_ACCESS_TOKEN"] ?? "")
for try await endpoint in client.endpoints.list() {
    print(endpoint.id, endpoint.type, endpoint.name.value)
}
let lights = try await client.endpoints.query(EndpointFilter(name: "sdk-test-swift-lamp", interfaces: "power"))
if let lamp = lights.first {
    let request = try await client.control(ControlTarget(lamp), power.turnOff(), wait: true)
    print("turn-off:", request.status)
}
