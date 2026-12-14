/// Every item of a paginated operation, fetched page by page as you iterate:
///
/// ```swift
/// for try await endpoint in client.api.endpoints.listEndpointsAll() { ... }
/// ```
///
/// Pages are requested lazily; breaking out of the loop stops fetching. A page that repeats the
/// previous token ends the sequence.
public struct PageSequence<Element: Sendable>: AsyncSequence, Sendable {
    /// Fetches the page for a token (nil for the first page) and returns its items and next token.
    public typealias Fetch = @Sendable (String?) async throws -> ([Element], String?)

    let fetch: Fetch

    public init(_ fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(fetch: fetch) }

    public struct AsyncIterator: AsyncIteratorProtocol {
        let fetch: Fetch
        var buffer: [Element] = []
        var index = 0
        var token: String?
        var started = false
        var done = false

        public mutating func next() async throws -> Element? {
            while index >= buffer.count {
                if done { return nil }
                try Task.checkCancellation()
                let (items, next) = try await fetch(started ? token : nil)
                started = true
                buffer = items
                index = 0
                if let next, !next.isEmpty, next != token {
                    token = next
                } else {
                    done = true
                }
            }
            defer { index += 1 }
            return buffer[index]
        }
    }

    /// Collects every item into an array.
    public func collect() async throws -> [Element] {
        var out: [Element] = []
        for try await item in self { out.append(item) }
        return out
    }
}
