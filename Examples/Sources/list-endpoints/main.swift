// Lists every endpoint you can see, then the lights with their power state.
//
//   PORTOS_ACCESS_TOKEN=... swift run list-endpoints
import Foundation
import PortOS

guard let token = ProcessInfo.processInfo.environment["PORTOS_ACCESS_TOKEN"], !token.isEmpty else {
    print("set PORTOS_ACCESS_TOKEN")
    exit(2)
}
let client = PortOSClient(token: token)

var count = 0
for try await endpoint in client.endpoints.list() {
    count += 1
    print("\(endpoint.type.padding(toLength: 14, withPad: " ", startingAt: 0)) \(endpoint.name.value)  (\(endpoint.id))")
}
print("\(count) endpoint(s)")

for light in try await client.endpoints.query(EndpointFilter(type: "LIGHT"), attributes: true) {
    let state = try client.readAttribute(light, power.attributes.power)
    print("\(light.name.value): \(state?.value.rawValue ?? "unknown")")
}
