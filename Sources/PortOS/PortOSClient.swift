import Foundation

/// Exact-match filters for ``PortOSClient/Endpoints-swift.struct/query(_:attributes:pageSize:options:)``;
/// set keys are ANDed.
public struct EndpointFilter: Sendable, Hashable {
    public var id: String?
    public var name: String?
    public var type: String?
    public var ownerId: String?
    public var manufacturer: String?
    public var model: String?
    public var serialNumber: String?
    public var enablement: String?
    /// Endpoints declaring this capability interface name, e.g. `power`.
    public var interfaces: String?
    /// Members of this readable endpoint group.
    public var groupId: String?

    public init(
        id: String? = nil, name: String? = nil, type: String? = nil, ownerId: String? = nil, manufacturer: String? = nil,
        model: String? = nil, serialNumber: String? = nil, enablement: String? = nil, interfaces: String? = nil,
        groupId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.ownerId = ownerId
        self.manufacturer = manufacturer
        self.model = model
        self.serialNumber = serialNumber
        self.enablement = enablement
        self.interfaces = interfaces
        self.groupId = groupId
    }

    /// The Query expression: one `match` per set key (sorted by key), ANDed.
    public var query: Query {
        let pairs: [(String, String?)] = [
            ("enablement", enablement), ("groupId", groupId), ("id", id), ("interfaces", interfaces),
            ("manufacturer", manufacturer), ("model", model), ("name", name), ("ownerId", ownerId),
            ("serialNumber", serialNumber), ("type", type),
        ]
        let nodes = pairs.compactMap { k, v in v.map { Query(match: QueryComparator(key: k, value: $0)) } }
        if nodes.isEmpty { return Query() }
        return nodes.count == 1 ? nodes[0] : Query(and: nodes)
    }
}

/// A message target: an endpoint id, optionally with a target type and a provider route.
public struct ControlTarget: Sendable, ExpressibleByStringLiteral {
    public var id: String
    public var targetType: CreateMessageTargetType
    public var routeId: String?

    public init(_ id: String, targetType: CreateMessageTargetType = .endpoint, routeId: String? = nil) {
        self.id = id
        self.targetType = targetType
        self.routeId = routeId
    }

    public init(stringLiteral value: String) { self.init(value) }

    /// Targets an endpoint you read.
    public init(_ endpoint: Endpoint, routeId: String? = nil) { self.init(endpoint.id, routeId: routeId) }
}

/// The parts of a resource id `port1/<principalType>/<principalId>/<collection>/<id>`.
public struct ResourceIDParts: Sendable, Hashable {
    public let namespace: String
    public let principalType: String
    public let principalId: String
    public let id: String

    /// Splits `port1/principals/abc/subscriptions/xyz` into the path parameters operations take.
    public init(_ resourceID: String, collection: String) throws {
        let parts = resourceID.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, parts[3] == collection, !parts.contains(where: \.isEmpty) else {
            throw PortOSError.invalidArgument("not a \(collection) id: \(resourceID)")
        }
        namespace = parts[0]
        principalType = parts[1]
        principalId = parts[2]
        id = parts[4]
    }
}

/// Reports whether a message request status is final (anything but QUEUED and IN_PROGRESS,
/// unknown statuses included).
public func isFinalStatus(_ status: MessageRequestStatus) -> Bool {
    status != .queued && status != .inProgress
}

/// The Port OS client: the common tasks as one call each, plus every operation under ``api``.
///
/// ```swift
/// let client = PortOSClient(token: token)
/// let lamps = try await client.endpoints.query(EndpointFilter(name: "Floor lamp"))
/// let request = try await client.control(ControlTarget(lamps[0]), power.turnOff(), wait: true)
/// print(request.status) // SUCCEEDED, PARTIALLY_SUCCEEDED or FAILED
/// ```
public final class PortOSClient: Sendable {
    /// Every API operation, grouped by tag: `client.api.endpoints.listEndpoints(...)`.
    public let api: PortOSAPI
    public let transport: Transport
    /// Find and read endpoints.
    public let endpoints: Endpoints
    /// Manage subscriptions.
    public let subscriptions: Subscriptions
    /// Manage endpoint simulators (simulated devices).
    public let simulators: Simulators

    public init(_ configuration: PortOSConfiguration = PortOSConfiguration()) {
        transport = Transport(configuration)
        api = PortOSAPI(executor: transport)
        endpoints = Endpoints(api: api)
        subscriptions = Subscriptions(api: api)
        simulators = Simulators(api: api)
    }

    /// A client with a fixed access token and otherwise default configuration.
    public convenience init(token: String, baseURL: URL = URL(string: PortOSContract.defaultBaseURL)!) {
        self.init(PortOSConfiguration(baseURL: baseURL, credentials: StaticTokenCredential(token)))
    }

    public var configuration: PortOSConfiguration { transport.configuration }

    // MARK: Endpoints

    public struct Endpoints: Sendable {
        let api: PortOSAPI

        /// Every endpoint the caller can see (all pages).
        public func list(_ params: ListEndpointsParams = .init(), options: RequestOptions = .init()) -> PageSequence<Endpoint> {
            api.endpoints.listEndpointsAll(params, options: options)
        }

        /// Every endpoint matching `filter` (exact matches, ANDed).
        public func query(_ filter: EndpointFilter, attributes: Bool = false, pageSize: Int? = nil, options: RequestOptions = .init()) async throws -> [Endpoint] {
            try await queryAll(filter.query, attributes: attributes, pageSize: pageSize, options: options).collect()
        }

        /// Every endpoint matching a raw Query expression.
        public func query(_ query: Query, attributes: Bool = false, pageSize: Int? = nil, options: RequestOptions = .init()) async throws -> [Endpoint] {
            try await queryAll(query, attributes: attributes, pageSize: pageSize, options: options).collect()
        }

        /// Endpoints matching `filter`, page by page.
        public func queryAll(_ filter: EndpointFilter, attributes: Bool = false, pageSize: Int? = nil, options: RequestOptions = .init()) -> PageSequence<Endpoint> {
            queryAll(filter.query, attributes: attributes, pageSize: pageSize, options: options)
        }

        /// Endpoints matching a raw Query expression, page by page.
        public func queryAll(_ query: Query, attributes: Bool = false, pageSize: Int? = nil, options: RequestOptions = .init()) -> PageSequence<Endpoint> {
            let api = self.api
            return PageSequence { token in
                var body = EndpointQueryRequest(query: query)
                if attributes { body.expand = [.interfacesAttributes] }
                if pageSize != nil || token != nil {
                    body.paginationContext = PaginationRequestContext(maxResults: pageSize, nextToken: token)
                }
                let page = try await api.endpoints.endpointQuery(body, options: options)
                return (page.results, page.paginationContext?.nextToken)
            }
        }

        /// Reads one endpoint by id with its attribute states; nil when not found. `fresh` asks the
        /// device for current values (`forceDeviceAttributeQuery`); otherwise values may be absent.
        public func get(_ id: String, fresh: Bool = false, options: RequestOptions = .init()) async throws -> Endpoint? {
            var params = ListEndpointsParams(id: id, expand: [.interfacesAttributes])
            if fresh { params.forceDeviceAttributeQuery = true }
            return try await api.endpoints.listEndpoints(params, options: options).results.first
        }
    }

    // MARK: Subscriptions

    public struct Subscriptions: Sendable {
        let api: PortOSAPI

        public func list(options: RequestOptions = .init()) -> PageSequence<Subscription> {
            api.subscriptions.listSubscriptionsAll(options: options)
        }

        public func get(_ id: String, options: RequestOptions = .init()) async throws -> Subscription {
            let p = try ResourceIDParts(id, collection: "subscriptions")
            return try await api.subscriptions.getSubscription(
                GetSubscriptionParams(namespace: p.namespace, principalType: p.principalType, principalId: p.principalId, subscriptionId: p.id),
                options: options)
        }

        public func create(_ subscription: SubscriptionInput, options: RequestOptions = .init()) async throws -> Subscription {
            try await api.subscriptions.upsertSubscription(UpsertSubscriptionRequest(subscription: subscription), options: options)
        }

        /// Deletes a subscription; reads its current ETag for If-Match unless `ifMatch` is given.
        public func delete(_ id: String, ifMatch: String? = nil, options: RequestOptions = .init()) async throws {
            let p = try ResourceIDParts(id, collection: "subscriptions")
            var tag = ifMatch
            if tag == nil {
                let (current, header) = try await withETag(options) { o in
                    try await api.subscriptions.getSubscription(
                        GetSubscriptionParams(namespace: p.namespace, principalType: p.principalType, principalId: p.principalId, subscriptionId: p.id),
                        options: o)
                }
                tag = entityTag(header, current.etag)
            }
            try await api.subscriptions.deleteSubscription(
                DeleteSubscriptionParams(namespace: p.namespace, principalType: p.principalType, principalId: p.principalId, subscriptionId: p.id, ifMatch: tag!),
                options: options)
        }
    }

    // MARK: Simulators

    public struct Simulators: Sendable {
        let api: PortOSAPI

        public func list(options: RequestOptions = .init()) -> PageSequence<Simulator> {
            api.endpointSimulators.listSimulatorsAll(options: options)
        }

        public func get(_ id: String, options: RequestOptions = .init()) async throws -> Simulator {
            try await api.endpointSimulators.getSimulator(GetSimulatorParams(id: id), options: options)
        }

        public func create(_ body: UpsertSimulatorRequest, options: RequestOptions = .init()) async throws -> Simulator {
            try await api.endpointSimulators.upsertSimulator(body, options: options)
        }

        /// Deletes a simulator; reads its current ETag for If-Match unless `ifMatch` is given.
        public func delete(_ id: String, ifMatch: String? = nil, options: RequestOptions = .init()) async throws {
            var tag = ifMatch
            if tag == nil {
                let (current, header) = try await withETag(options) { o in
                    try await api.endpointSimulators.getSimulator(GetSimulatorParams(id: id), options: o)
                }
                tag = entityTag(header, current.etag)
            }
            try await api.endpointSimulators.deleteSimulator(DeleteSimulatorParams(id: id, ifMatch: tag!), options: options)
        }
    }

    // MARK: Messages

    /// Sends a capability message (`power.turnOff()`, `brightness.setBrightness(...)`) to a target as
    /// a durable message request (`upsertMessageRequest`). The call carries an Idempotency-Key, so a
    /// retry attaches to the same request and never resends the command. With `wait: true` it
    /// returns once the request is final.
    public func control<Body>(
        _ target: ControlTarget, _ message: CapabilityMessage<Body>, responseType: CreateMessageRequestResponseType? = nil,
        routeId: String? = nil, wait: Bool = false, options: RequestOptions = .init()
    ) async throws -> MessageRequest {
        let payload: CapabilityRequestMessage = try JSONValue(encoding: message).decode()
        var t = CreateMessageTarget(id: target.id, type: target.targetType)
        t.routeId = routeId ?? target.routeId
        let body = CreateMessageRequest(message: payload, responseType: responseType, target: t)
        var createOptions = options
        if createOptions.idempotencyKey == nil { createOptions.idempotencyKey = UUID().uuidString.lowercased() }
        let (created, etag) = try await withETag(createOptions) { o in try await self.api.messages.upsertMessageRequest(body, options: o) }
        if !wait || isFinalStatus(created.status) { return created }
        var readOptions = options
        readOptions.idempotencyKey = nil
        return try await waitLoop(created, etag: etag, pollSeconds: 30, options: readOptions)
    }

    /// Waits until a message request is final, using the server's ETag long poll
    /// (`If-None-Match` + `Prefer: wait=<n>`). Cancel the task to stop earlier.
    public func waitForResult(_ id: String, pollSeconds: Int = 30, options: RequestOptions = .init()) async throws -> MessageRequest {
        let (current, etag) = try await withETag(options) { o in try await self.api.messages.getMessageRequest(GetMessageRequestParams(id: id), options: o) }
        return try await waitLoop(current, etag: etag, pollSeconds: pollSeconds, options: options)
    }

    /// Waits until `request` is final (returns it at once when it already is).
    public func waitForResult(_ request: MessageRequest, pollSeconds: Int = 30, options: RequestOptions = .init()) async throws -> MessageRequest {
        if isFinalStatus(request.status) { return request }
        return try await waitForResult(request.id, pollSeconds: pollSeconds, options: options)
    }

    private func waitLoop(_ start: MessageRequest, etag: String?, pollSeconds: Int, options: RequestOptions) async throws -> MessageRequest {
        let wait = max(1, min(30, pollSeconds))
        var o = options
        // The server holds each poll up to `wait` seconds; give the attempt room beyond that.
        if o.timeout == nil { o.timeout = Double(wait + 15) }
        var current = start
        var tag = etag
        while !isFinalStatus(current.status) {
            try Task.checkCancellation()
            guard let ifNoneMatch = tag else {
                // No ETag to long-poll on: plain polling, once a second.
                try await configuration.clock.sleep(seconds: 1)
                (current, tag) = try await withETag(o) { o in try await self.api.messages.getMessageRequest(GetMessageRequestParams(id: current.id), options: o) }
                continue
            }
            do {
                let id = current.id
                (current, tag) = try await withETag(o) { o in
                    try await self.api.messages.getMessageRequest(GetMessageRequestParams(id: id, ifNoneMatch: ifNoneMatch, prefer: "wait=\(wait)"), options: o)
                }
            } catch let e as APIError where e.status == 304 {
                continue  // unchanged within the wait
            }
        }
        return current
    }

    // MARK: Attributes

    /// Reads a typed attribute (`power.attributes.power`) of an endpoint read with attributes; nil when absent.
    public func readAttribute<Value>(_ endpoint: Endpoint, _ attribute: CapabilityAttribute<Value>) throws -> Value? {
        guard let state = endpoint.attributes?.first(where: { $0.namespace == attribute.namespace && $0.name == attribute.name }),
            let value = state.value
        else { return nil }
        return try attribute.decode(.object(value))
    }

    /// Reads a typed attribute of an endpoint by id, asking the device for a fresh value.
    public func readAttribute<Value>(_ endpointID: String, _ attribute: CapabilityAttribute<Value>, options: RequestOptions = .init()) async throws -> Value? {
        guard let endpoint = try await endpoints.get(endpointID, fresh: true, options: options) else { return nil }
        return try readAttribute(endpoint, attribute)
    }
}

/// Runs `read` with an onResponse hook that captures the ETag header, and returns both.
func withETag<T: Sendable>(_ options: RequestOptions, _ read: (RequestOptions) async throws -> T) async throws -> (T, String?) {
    let box = ETagBox()
    var o = options
    let previous = options.onResponse
    o.onResponse = { res in
        box.set(res.etag)
        previous?(res)
    }
    let value = try await read(o)
    return (value, box.value)
}

private final class ETagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tag: String?
    func set(_ v: String?) { lock.lock(); tag = v; lock.unlock() }
    var value: String? { lock.lock(); defer { lock.unlock() }; return tag }
}

/// The quoted entity tag for If-Match / If-None-Match: the ETag header, else the body etag.
func entityTag(_ header: String?, _ bodyEtag: String) -> String {
    if let header, !header.isEmpty { return header }
    return bodyEtag.hasPrefix("\"") || bodyEtag.hasPrefix("W/\"") ? bodyEtag : "\"\(bodyEtag)\""
}
