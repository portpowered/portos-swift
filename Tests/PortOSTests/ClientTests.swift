import Foundation
import XCTest
@testable import PortOS

final class ClientTests: XCTestCase {
    func messageRequest(_ status: String) -> String {
        #"{"id":"mr-1","status":"\#(status)","deadline":"2026-01-01T00:00:00Z","errors":[],"results":[],"syncDeadlineSeconds":10}"#
    }

    func testControlSendsTheCapabilityMessageWithAKey() async throws {
        let http = FakeHTTP([json(200, messageRequest("SUCCEEDED"))])
        let result = try await client(http).control("ep-1", power.turnOff(), routeId: "r-1")
        XCTAssertEqual(result.status, .succeeded)
        let req = http.requests[0]
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.url.path, "/message-requests")
        XCTAssertNotNil(req.header("Idempotency-Key"))
        XCTAssertEqual(try bodyJSON(req), [
            "target": ["id": "ep-1", "type": "ENDPOINT", "routeId": "r-1"],
            "message": [
                "header": ["namespace": "port1/systems/zero/capability-interfaces/power", "name": "turn-off", "version": "1.0"],
                "body": [:],
            ],
        ])
    }

    func testControlWaitLongPollsWithETag() async throws {
        let http = FakeHTTP([
            json(200, messageRequest("QUEUED"), headers: ["ETag": #""v1""#]),
            HTTPResponse(statusCode: 304, headers: ["ETag": #""v1""#]),
            json(200, messageRequest("SUCCEEDED"), headers: ["ETag": #""v2""#]),
        ])
        let result = try await client(http).control(ControlTarget("ep-1"), power.turnOn(), wait: true)
        XCTAssertEqual(result.status, .succeeded)
        XCTAssertEqual(http.requests.count, 3)
        for poll in http.requests.dropFirst() {
            XCTAssertEqual(poll.method, "GET")
            XCTAssertEqual(poll.url.path, "/message-requests/mr-1")
            XCTAssertEqual(poll.header("If-None-Match"), #""v1""#)
            XCTAssertEqual(poll.header("Prefer"), "wait=30")
            XCTAssertNil(poll.header("Idempotency-Key"))
        }
    }

    func testSimulatorDeleteReadsETagForIfMatch() async throws {
        let http = FakeHTTP([
            json(200, #"{"id":"sdk-test-swift-1","etag":"abc","device_type":"LIGHT","name":{"type":"plain","value":"x"}}"#),
            HTTPResponse(statusCode: 204),
        ])
        try await client(http).simulators.delete("sdk-test-swift-1")
        XCTAssertEqual(http.requests.map(\.method), ["GET", "DELETE"])
        XCTAssertEqual(http.requests[1].header("If-Match"), #""abc""#)
    }

    func testSubscriptionIDsAreParsed() async throws {
        XCTAssertThrowsError(try ResourceIDParts("nope", collection: "subscriptions"))
        let p = try ResourceIDParts("port1/principals/abc/subscriptions/xyz", collection: "subscriptions")
        XCTAssertEqual([p.namespace, p.principalType, p.principalId, p.id], ["port1", "principals", "abc", "xyz"])
    }

    func testReadAttribute() async throws {
        let http = FakeHTTP([json(200, """
            {"results":[{"id":"ep-1","name":{"type":"plain","value":"Lamp"},"enablement":"ENABLED","etag":"e","interfaces":[],"ownerId":"o","type":"LIGHT",
              "attributes":[{"namespace":"port1/systems/zero/capability-interfaces/power","name":"power","value":{"value":"ON"},
                "autoUpdateFrequency":"NEVER","retrievability":"RETRIEVABLE"}]}],"paginationContext":{}}
            """)])
        let c = client(http)
        let value = try await c.readAttribute("ep-1", power.attributes.power)
        XCTAssertEqual(value?.value, .on)
        XCTAssertEqual(http.requests[0].url.query, "id=ep-1&expand=interfaces.attributes&forceDeviceAttributeQuery=true")
    }

    func testEndpointFilterQuery() throws {
        XCTAssertEqual(try JSONValue(encoding: EndpointFilter().query), [:])
        XCTAssertEqual(try JSONValue(encoding: EndpointFilter(name: "Lamp").query), ["match": ["key": "name", "value": "Lamp"]])
    }
}

final class ModelTests: XCTestCase {
    func testUnknownEnumValuesRoundTrip() throws {
        let decoded = try JSONDecoder().decode([MessageRequestStatus].self, from: Data(#"["SUCCEEDED","SOMETHING_NEW"]"#.utf8))
        XCTAssertEqual(decoded[0], .succeeded)
        XCTAssertEqual(decoded[1].rawValue, "SOMETHING_NEW")
        XCTAssertFalse(MessageRequestStatus.knownValues.contains(decoded[1]))
        XCTAssertTrue(isFinalStatus(decoded[1]))
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self), #"["SUCCEEDED","SOMETHING_NEW"]"#)
    }

    func testUnknownUnionVariantsRoundTrip() throws {
        let input = #"{"future":{"a":[1,2.5,null,true]},"type":"QUANTUM"}"#
        let plugin = try JSONDecoder().decode(Plugin.self, from: Data(input.utf8))
        guard case .unknown(let raw) = plugin else { return XCTFail("expected unknown, got \(plugin)") }
        XCTAssertEqual(raw["type"], "QUANTUM")
        XCTAssertEqual(try JSONValue(encoding: plugin), try JSONDecoder().decode(JSONValue.self, from: Data(input.utf8)))
    }

    func testKnownUnionVariantDecodes() throws {
        let urls = try JSONDecoder().decode([RtcIceServerUrls].self, from: Data(#"["stun:a.test", ["stun:b.test"], 42]"#.utf8))
        guard case .rtcStunUrl = urls[0], case .array(let list) = urls[1], case .unknown(let raw) = urls[2] else {
            return XCTFail("unexpected \(urls)")
        }
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(raw, 42)
    }

    func testCapabilityMessageDecodesAsRequestMessage() throws {
        let message: CapabilityRequestMessage = try JSONValue(encoding: power.turnOff()).decode()
        if case .unknown = message { XCTFail("power/turn-off should match a known variant") }
        XCTAssertEqual(try JSONValue(encoding: message), try JSONValue(encoding: power.turnOff()))
    }

    func testRecursiveQueryRoundTrips() throws {
        var q = Query(match: QueryComparator(key: "name", value: "a"))
        q.not = Query(match: QueryComparator(key: "type", value: "LIGHT"))
        let back = try JSONDecoder().decode(Query.self, from: try JSONEncoder().encode(q))
        XCTAssertEqual(back, q)
        XCTAssertEqual(try JSONValue(encoding: q)["not"]?["match"]?["key"], "type")
    }

    func testContractMetadata() {
        XCTAssertEqual(PortOSContract.version, "0.5.28")
        XCTAssertTrue(PortOSVersion.userAgent.hasPrefix("portos-swift/"))
        XCTAssertNotNil(PortOSCapabilities.all["power@1.0"])
    }
}
