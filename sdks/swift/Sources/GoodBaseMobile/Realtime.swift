import Foundation
import GoodBaseAPI
import Observation
import PhoenixNectar

@Observable @MainActor public final class Realtime {
    private struct Update: Decodable, Sendable {}
    private var socket: Socket?
    public var connection: ObjectIdentifier? { socket.map(ObjectIdentifier.init) }

    public init() {}

    /// PhoenixNectar takes synchronous connect parameters. Mint a fresh handshake on each reconnect.
    public func connect(server: URL, user: UserOperations, disconnected: () async -> Void) async {
        guard var endpoint = URLComponents(url: server.appending(path: "api/v1/socket"), resolvingAgainstBaseURL: false) else { return }
        endpoint.scheme = server.scheme == "https" ? "wss" : "ws"
        guard let address = endpoint.string else { return }
        var delay = 1
        while !Task.isCancelled {
            var connection: Socket?
            do {
                let token = try await user.socketTokenCreate(.init()).data.token
                try Task.checkCancellation()
                let socket = try Socket(endpoint: address, connectParamsProvider: { ["token": token] })
                connection = socket
                try await socket.connect()
                let states = await socket.connectionStateStream()
                // connect() starts the transport; the first state can still be .connecting.
                for await state in states {
                    try Task.checkCancellation()
                    if state == .connecting { continue }
                    guard state == .connected else { break }
                    self.socket = socket
                    delay = 1
                }
            } catch { /* Retry with a new short-lived token below. */ }
            if socket === connection { socket = nil }
            await connection?.disconnect()
            guard !Task.isCancelled else { return }
            await disconnected()
            try? await Task.sleep(for: .seconds(delay))
            delay = min(30, delay * 2)
        }
    }

    /// Bind to `.task(id: realtime.connection)`. Refresh after joining to cover missed events.
    public func listen(_ topic: String, events: [String], refresh: @escaping @MainActor @Sendable () async -> Void) async {
        guard let socket else { return }
        var delay = 1
        while !Task.isCancelled && self.socket === socket {
            var joined: Channel?
            do {
                let channel = try await socket.joinChannel(topic)
                joined = channel
                let (changes, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                await withTaskGroup(of: Void.self) { group in
                    for event in events {
                        let updates = await channel.subscribe(to: Event<Update>(event))
                        group.addTask {
                            defer { sink.finish() }
                            do { for try await _ in updates { sink.yield(()) } }
                            catch { return }
                        }
                    }
                    sink.yield(())
                    for await _ in changes {
                        guard !Task.isCancelled else { break }
                        await refresh()
                    }
                    group.cancelAll()
                }
            } catch { /* A failed join does not tear down other topics. */ }
            if let joined, self.socket === socket { _ = try? await joined.leave() }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(30, delay * 2)
        }
    }
}
