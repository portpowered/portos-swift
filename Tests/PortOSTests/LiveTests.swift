import Foundation
import XCTest
import PortOS

// Live tests run against production only when PORTOS_ACCESS_TOKEN is set. They read, and they
// write only to a simulator they create (named sdk-test-swift-*) and delete. The token is never printed.

final class LiveTests: XCTestCase {
    func liveClient() throws -> PortOSClient {
        guard let token = ProcessInfo.processInfo.environment["PORTOS_ACCESS_TOKEN"], !token.isEmpty else {
            throw XCTSkip("PORTOS_ACCESS_TOKEN not set")
        }
        let base = ProcessInfo.processInfo.environment["PORTOS_BASE_URL"].flatMap(URL.init(string:))
        return PortOSClient(PortOSConfiguration(
            baseURL: base ?? URL(string: PortOSContract.defaultBaseURL)!, credentials: .token(token),
            userAgentSuffix: "portos-swift-live-test"))
    }

    func testLiveListAndQuery() async throws {
        let client = try liveClient()
        var listed = 0
        for try await endpoint in client.endpoints.list(.init(maxResults: 1)) {
            XCTAssertFalse(endpoint.id.isEmpty)
            listed += 1
            if listed == 3 { break }
        }
        print("listed \(listed) endpoint(s) at one per page")
        let lights = try await client.endpoints.queryAll(EndpointFilter(type: "LIGHT"), pageSize: 5).prefix(5).collectArray()
        XCTAssertTrue(lights.allSatisfy { $0.type == "LIGHT" })
        print("query matched \(lights.count) LIGHT endpoint(s) (first page)")
    }

    func testLiveSimulatorControl() async throws {
        let client = try liveClient()
        let name = "sdk-test-swift-\(UUID().uuidString.prefix(8).lowercased())"
        let sim = try await client.simulators.create(UpsertSimulatorRequest(deviceType: .light, name: TypeValue(type: "PLAIN", value: name)))
        print("created simulator \(name)")
        do {
            let endpointID = try XCTUnwrap(sim.associatedEndpointId, "simulator has no associated endpoint")
            func send<Body>(_ message: CapabilityMessage<Body>) async throws {
                let created = try await client.control(ControlTarget(endpointID), message)
                let final = try await client.waitForResult(created)
                XCTAssertTrue(isFinalStatus(final.status))
                XCTAssertEqual(final.status, .succeeded, "\(message.header.name): \(final.errors)")
                print("\(message.header.name) reached \(final.status) (\(final.results.count) result(s))")
            }
            try await send(power.turnOn())
            try await send(power.turnOff())
            let state = try await client.readAttribute(endpointID, power.attributes.power)
            print("power attribute after turn-off: \(state.map { $0.value.rawValue } ?? "absent")")
        } catch {
            try? await client.simulators.delete(sim.id)
            throw error
        }
        try await client.simulators.delete(sim.id)
        print("deleted simulator \(name)")
    }
}

extension AsyncSequence {
    func collectArray() async throws -> [Element] {
        var out: [Element] = []
        for try await e in self { out.append(e) }
        return out
    }
}
