@testable import LurosAgent
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("A model request the network failed")
struct NetworkRecoveryTests {
    /// One attempt as a provider streams it: its events, then its end.
    struct Attempt {
        var events: [AssistantMessageEvent]
        var final: AssistantMessage
    }

    /// The requests a scripted provider answers, the next attempt each.
    final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var attempts: [Attempt]
        private var made = 0

        init(_ attempts: [Attempt]) {
            self.attempts = attempts
        }

        var calls: Int {
            lock.withLock { made }
        }

        var stream: StreamFn {
            { _, _, _ in
                let attempt = self.lock.withLock {
                    self.made += 1
                    return self.attempts.removeFirst()
                }
                let (stream, out) = AssistantMessageStream.makeStream()
                for event in attempt.events {
                    out.push(event)
                }
                out.end(attempt.final)
                return stream
            }
        }
    }

    /// A route that comes back once it has been looked at `missing` times.
    final class Route: @unchecked Sendable {
        private let lock = NSLock()
        private var looks = 0
        private let missing: Int

        init(missing: Int) {
            self.missing = missing
        }

        var checks: Int {
            lock.withLock { looks }
        }

        var path: NetworkPath {
            NetworkPath {
                self.lock.withLock {
                    self.looks += 1
                    return self.looks > self.missing
                }
            }
        }
    }

    /// The waits a request said it began, in order.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var waits: [NetworkRecovery.Wait] = []

        var count: Int {
            lock.withLock { waits.count }
        }

        var kinds: [NetworkRecovery.Wait] {
            lock.withLock { waits }
        }

        func add(_ wait: NetworkRecovery.Wait) {
            lock.withLock { waits.append(wait) }
        }
    }

    private static let model = Model(id: "test-1", api: "test", provider: "test")
    private static let quick = NetworkRecovery.Patience(
        pathWait: 5000,
        pathPoll: 10,
        secureConnectionPause: 10,
        secureConnectionRetries: 2,
    )

    private static func message(_ content: [AssistantBlock], stopReason: StopReason = .stop) -> AssistantMessage {
        AssistantMessage(content: content, api: "test", provider: "test", model: model.id, stopReason: stopReason)
    }

    /// A request that failed with NSURLErrorDomain `code`, after `text`.
    private static func failure(_ code: Int, after text: String? = nil) -> Attempt {
        var events: [AssistantMessageEvent] = [.start(partial: message([]))]
        var content: [AssistantBlock] = []
        if let text {
            content = [.text(TextContent(text: text))]
            events.append(.textDelta(contentIndex: 0, delta: text, partial: message(content)))
        }
        var failed = message(content, stopReason: .error)
        failed.errorMessage = "Error Domain=NSURLErrorDomain Code=\(code)"
        failed.failure = ProviderFailure(message: "failed", transportDomain: NSURLErrorDomain, transportCode: code)
        events.append(.error(reason: .error, error: failed))
        return Attempt(events: events, final: failed)
    }

    private static func reply(_ text: String) -> Attempt {
        let done = message([.text(TextContent(text: text))])
        return Attempt(events: [
            .start(partial: message([])),
            .textDelta(contentIndex: 0, delta: text, partial: done),
            .done(reason: .stop, message: done),
        ], final: done)
    }

    /// The events the wrapped request streamed, and its end.
    private static func run(
        _ script: Script,
        path: NetworkPath = NetworkPath { true },
        patience: NetworkRecovery.Patience = quick,
        cancellation: CancellationHandle? = nil,
        waits: Counter,
    ) async throws -> (events: [String], final: AssistantMessage) {
        let stream = NetworkRecovery.stream(path: path, patience: patience, inner: script.stream) { waits.add($0) }
        let response = try await stream(model, Context(), StreamOptions(cancellation: cancellation))
        var events: [String] = []
        for await event in response {
            events.append(event.type)
        }
        return await (events, response.result())
    }

    @Test(.timeLimit(.minutes(1)))
    func `a failed handshake is asked again, and kwwk hears only the reply`() async throws {
        let script = Script([Self.failure(NSURLErrorSecureConnectionFailed), Self.reply("Hello.")])
        let waits = Counter()
        let (events, final) = try await Self.run(script, waits: waits)
        #expect(final.stopReason == .stop && final.content == [.text(TextContent(text: "Hello."))])
        #expect(events == ["start", "start", "text_delta", "done"], "no error of the failed attempt")
        #expect(script.calls == 2)
        #expect(waits.kinds == [.handshake])
    }

    @Test(.timeLimit(.minutes(1)))
    func `a handshake that keeps failing is asked again twice, then handed on`() async throws {
        let script = Script(Array(repeating: Self.failure(NSURLErrorSecureConnectionFailed), count: 3))
        let waits = Counter()
        let (events, final) = try await Self.run(script, waits: waits)
        #expect(final.stopReason == .error && final.failure?.transportCode == NSURLErrorSecureConnectionFailed)
        #expect(events.last == "error")
        #expect(script.calls == 3)
        #expect(waits.count == 2)
    }

    /// An empty reply from the server (-1011) is one of them from kwwk
    /// 0.1.118, which retries it as it does a lost connection.
    @Test(.timeLimit(.minutes(1)), arguments: [NSURLErrorNotConnectedToInternet, NSURLErrorBadServerResponse])
    func `an offline request is handed to kwwk once the route is back, not asked again here`(code: Int) async throws {
        let script = Script([Self.failure(code)])
        let route = Route(missing: 5)
        let waits = Counter()
        let (events, final) = try await Self.run(script, path: route.path, waits: waits)
        #expect(final.failure?.transportCode == code, "kwwk retries it, as before")
        #expect(events == ["start", "error"])
        #expect(route.checks > 5, "held until the route came back")
        #expect(script.calls == 1)
        #expect(waits.kinds == [.route], "and said to be waiting for the network, not asked again")
    }

    @Test(.timeLimit(.minutes(1)))
    func `with a route already there an offline failure goes straight to kwwk's own retry`() async throws {
        let script = Script([Self.failure(NSURLErrorNotConnectedToInternet)])
        let waits = Counter()
        let (_, final) = try await Self.run(script, waits: waits)
        #expect(final.failure?.transportCode == NSURLErrorNotConnectedToInternet)
        #expect(waits.count == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func `a route that stays away is waited for only so long`() async throws {
        let script = Script([Self.failure(NSURLErrorNetworkConnectionLost)])
        let waits = Counter()
        var patience = Self.quick
        patience.pathWait = 200
        let started = Date()
        let (_, final) = try await Self.run(script, path: NetworkPath { false }, patience: patience, waits: waits)
        #expect(Date().timeIntervalSince(started) >= 0.2)
        #expect(final.failure?.transportCode == NSURLErrorNetworkConnectionLost)
        #expect(waits.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func `a failure after the reply began is kwwk's to take back, never asked again here`() async throws {
        let script = Script([Self.failure(NSURLErrorSecureConnectionFailed, after: "Partial"), Self.reply("Again")])
        let waits = Counter()
        let (events, final) = try await Self.run(script, path: NetworkPath { false }, waits: waits)
        #expect(final.failure?.transportCode == NSURLErrorSecureConnectionFailed)
        #expect(events == ["start", "text_delta", "error"])
        #expect(script.calls == 1)
        #expect(waits.count == 0)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [NSURLErrorServerCertificateUntrusted, NSURLErrorBadURL])
    func `a certificate that will not do, and any other failure, passes straight through`(code: Int) async throws {
        let script = Script([Self.failure(code)])
        let waits = Counter()
        let (_, final) = try await Self.run(script, path: NetworkPath { false }, waits: waits)
        #expect(final.failure?.transportCode == code)
        #expect(script.calls == 1)
        #expect(waits.count == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func `stopping the request ends the wait at once`() async throws {
        let script = Script([Self.failure(NSURLErrorNotConnectedToInternet)])
        let waits = Counter()
        let cancellation = CancellationHandle()
        var patience = Self.quick
        patience.pathWait = 60000
        let stop = Task {
            try await Task.sleep(for: .milliseconds(100))
            cancellation.cancel()
        }
        let (events, final) = try await Self.run(
            script, path: NetworkPath { false }, patience: patience, cancellation: cancellation, waits: waits,
        )
        _ = try await stop.value
        #expect(final.stopReason == .aborted)
        #expect(events == ["start", "error"])
    }

    // MARK: - In a session

    private static func session(
        _ home: TemporaryHome,
        _ faux: FauxProviderRegistration,
        network: NetworkPath = NetworkPath { true },
    ) async throws -> AgentSession {
        try await AgentSession(
            configuration: AgentSessionConfiguration(
                project: home.project,
                provider: .registered(faux.getModel()),
                approval: ApprovalPolicy(mode: .relaxed),
                dataRoot: home.dataRoot,
                network: network,
            ),
            backend: MockBackend(),
            digests: MockDigestLedger(),
            credentials: DeliveredCredentialSource(),
        )
    }

    /// A reply the network failed, as the faux provider streams one.
    private static func fauxFailure(_ code: Int, text: String? = nil) -> FauxResponseStep {
        var failed = fauxAssistantMessage(
            blocks: text.map { [fauxText($0)] } ?? [],
            stopReason: .error,
            errorMessage: "Error Domain=NSURLErrorDomain Code=\(code)",
        )
        failed.failure = ProviderFailure(message: "failed", transportDomain: NSURLErrorDomain, transportCode: code)
        return .message(failed)
    }

    private static func events(of session: AgentSession, prompt: String) async throws -> [AgentSessionEvent] {
        let stream = try await session.events(afterSeq: 0)
        try await session.prompt(prompt)
        var events: [AgentSessionEvent] = []
        for await record in stream {
            events.append(record.event)
            if case .finished = record.event {
                break
            }
        }
        await session.waitForIdle()
        return events
    }

    private static func isCall(_ event: AgentSessionEvent) -> Bool {
        if case .toolCallStarted = event {
            return true
        }
        return false
    }

    private static func isMessage(_ event: AgentSessionEvent) -> Bool {
        if case .messageFinished = event {
            return true
        }
        return false
    }

    private static func isError(_ event: AgentSessionEvent) -> Bool {
        if case .error = event {
            return true
        }
        return false
    }

    /// kwwk asks again for a request the network failed after a call ran;
    /// the call is not run again, and the app hears the request is retried.
    @Test(.timeLimit(.minutes(1)))
    func `a request retried after a call runs it once and says it is reconnecting`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.write("README.md", "Hello\n")
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([
            .message(fauxAssistantMessage(blocks: [
                fauxToolCall(name: "file_read", arguments: ["reason": "Read the readme", "path": "README.md"]),
            ], stopReason: .toolUse)),
            Self.fauxFailure(NSURLErrorNotConnectedToInternet),
            Self.fauxFailure(NSURLErrorNotConnectedToInternet),
            .message(fauxAssistantMessage("It says hello.")),
        ])
        let session = try await Self.session(home, faux)
        let events = try await Self.events(of: session, prompt: "What does the readme say?")
        #expect(events.count(where: Self.isCall) == 1)
        #expect(events.count(where: { $0 == .reconnecting }) == 2)
        #expect(!events.contains(where: Self.isError))
        #expect(events.last == .finished(reason: .completed))
        await session.close()
    }

    /// With no route, the app hears the request waits for the network
    /// before it hears kwwk ask again.
    @Test(.timeLimit(.minutes(1)))
    func `a request with no route says it waits for the network, then is asked again`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([
            Self.fauxFailure(NSURLErrorNotConnectedToInternet),
            .message(fauxAssistantMessage("Back online.")),
        ])
        let session = try await Self.session(home, faux, network: Route(missing: 2).path)
        let events = try await Self.events(of: session, prompt: "Hi")
        let waiting = try #require(events.firstIndex(of: .waitingForNetwork))
        let asked = try #require(events.firstIndex(of: .reconnecting))
        #expect(waiting < asked && events.count(where: { $0 == .waitingForNetwork }) == 1)
        #expect(events.contains(.messageFinished(text: "Back online.")))
        #expect(!events.contains(where: Self.isError))
        #expect(events.last == .finished(reason: .completed))
        await session.close()
    }

    /// A failure kwwk does not ask again ends the turn at once, and its
    /// error says why in a reason the app reads.
    @Test(.timeLimit(.minutes(1)))
    func `a refused sign-in fails the turn at once with its reason`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        var refused = fauxAssistantMessage(blocks: [], stopReason: .error, errorMessage: "Invalid API key.")
        refused.failure = ProviderFailure(message: "Invalid API key.", httpStatus: 401)
        faux.setResponses([.message(refused)])
        let session = try await Self.session(home, faux)
        let events = try await Self.events(of: session, prompt: "Hi")
        #expect(faux.state.callCount == 1)
        #expect(events.contains(.error(message: "Invalid API key.", reason: .authentication)))
        #expect(!events.contains(.reconnecting) && !events.contains(.waitingForNetwork))
        #expect(events.last == .finished(reason: .failed))
        await session.close()
    }

    /// kwwk would end the turn on a failed handshake; it is asked again.
    @Test(.timeLimit(.minutes(1)))
    func `a failed handshake no longer fails the turn`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([
            Self.fauxFailure(NSURLErrorSecureConnectionFailed),
            .message(fauxAssistantMessage("Hello.")),
        ])
        let session = try await Self.session(home, faux)
        let events = try await Self.events(of: session, prompt: "Hi")
        #expect(faux.state.callCount == 2)
        #expect(events.contains(.reconnecting))
        #expect(events.contains(.messageFinished(text: "Hello.")))
        #expect(!events.contains(where: Self.isError))
        #expect(events.last == .finished(reason: .completed))
        await session.close()
    }

    /// kwwk takes back a reply the connection dropped halfway and asks
    /// again; the app hears the partial text is not the reply.
    @Test(.timeLimit(.minutes(1)))
    func `a reply cut off halfway is discarded before it is asked for again`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([
            Self.fauxFailure(NSURLErrorNetworkConnectionLost, text: "Partial ans"),
            .message(fauxAssistantMessage("Full answer.")),
        ])
        let session = try await Self.session(home, faux)
        let events = try await Self.events(of: session, prompt: "Hi")
        let starts = events.indices.filter { events[$0] == .messageStarted }
        let discarded = try #require(events.firstIndex(of: .messageDiscarded))
        #expect(starts.count == 2 && starts[0] < discarded && discarded < starts[1])
        let partial = events[starts[0] ..< discarded].compactMap { event -> String? in
            if case let .textDelta(text) = event {
                return text
            }
            return nil
        }
        #expect(partial.joined() == "Partial ans")
        #expect(events[discarded...].contains(.reconnecting))
        #expect(events.filter(Self.isMessage) == [.messageFinished(text: "Full answer.")])
        #expect(events.last == .finished(reason: .completed))
        await session.close()
    }

    // MARK: - Recovery after the provider's request retries end

    @Test
    func `session recovery defaults to fifteen seconds and three continuations`() {
        #expect(AgentSession.defaultNetworkRetryDelay == .seconds(15))
        #expect(AgentSession.maximumNetworkRetries == 3)
    }

    /// Each handshake gets the existing two request-level retries first.
    /// This exercises the session continuation even in an English locale,
    /// where kwwk already recognizes the system's connection-lost sentence.
    private static func exhaustedHandshake() -> [FauxResponseStep] {
        Array(repeating: fauxFailure(NSURLErrorSecureConnectionFailed), count: 3)
    }

    private static func hasScheduledContinuation(_ events: [AgentSessionEvent]) -> Bool {
        guard let failed = events.firstIndex(where: isError) else { return false }
        return events.dropFirst(failed + 1).contains(.reconnecting)
    }

    @Test(.timeLimit(.minutes(1)))
    func `an exhausted request continues the original input and removes only its failed reply`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses(Self.exhaustedHandshake() + [
            .factory { context, _, _, _ in
                #expect(context.messages.count(where: { $0.role == .user }) == 1)
                #expect(!context.messages.contains { message in
                    if case let .assistant(reply) = message { return reply.stopReason == .error }
                    return false
                })
                return fauxAssistantMessage("Recovered.")
            },
        ])
        let session = try await Self.session(home, faux)
        await session.setNetworkRetryDelayForTesting(.milliseconds(20))
        let events = try await Self.events(of: session, prompt: "Hi")
        #expect(faux.state.callCount == 4)
        #expect(events.contains(.messageFinished(text: "Recovered.")))
        #expect(events.last == .finished(reason: .completed))
        #expect(events.count(where: { if case .userMessage = $0 { true } else { false } }) == 1)
        #expect(events.count(where: { if case .finished = $0 { true } else { false } }) == 1)
        let transcript = try await session.log.readTranscript()
        #expect(transcript.count(where: { $0.role == .user }) == 1)
        #expect(!transcript.contains { message in
            if case let .assistant(reply) = message { return reply.stopReason == .error }
            return false
        })
        #expect(try await session.log.readConversation() == transcript, "a shorter history starts a segment")
        #expect(events.contains(where: Self.isError), "diagnostic events still keep the failed request")
        await session.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `three exhausted continuations end the turn and the next explicit run has a fresh budget`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses((0 ... AgentSession.maximumNetworkRetries).flatMap { _ in Self.exhaustedHandshake() })
        let session = try await Self.session(home, faux)
        await session.setNetworkRetryDelayForTesting(.milliseconds(20))
        let events = try await Self.events(of: session, prompt: "Hi")
        #expect(faux.state.callCount == 12, "initial request and three continuations, each tried three times")
        #expect(events.last == .finished(reason: .failed))
        let boundary = try await session.replayBoundary()
        faux.setResponses(Self.exhaustedHandshake() + [.message(fauxAssistantMessage("Fresh budget."))])
        let stream = try await session.events(afterSeq: boundary)
        try await session.prompt("Try again")
        var next: [AgentSessionEvent] = []
        for await record in stream {
            next.append(record.event)
            if case .finished = record.event { break }
        }
        await session.waitForIdle()
        #expect(next.contains(.messageFinished(text: "Fresh budget.")))
        #expect(next.last == .finished(reason: .completed))
        await session.close()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func `Stop and close during the continuation wait start no further request`(closing: Bool) async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses(Self.exhaustedHandshake() + [.message(fauxAssistantMessage("Must not run."))])
        let session = try await Self.session(home, faux)
        let recorded = try await StopTests.Recorded(session)
        try await session.prompt("Hi")
        #expect(await recorded.wait(until: Self.hasScheduledContinuation))
        let started = Date()
        if closing { await session.close() } else {
            await session.abort()
            await session.waitForIdle()
        }
        #expect(Date().timeIntervalSince(started) < 3, "the fifteen-second waiter is cancelled")
        #expect(faux.state.callCount == 3)
        if !closing { await session.close() }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func `fresh reader input supersedes recovery even before its wait is registered`(atFailure: Bool) async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses(Self.exhaustedHandshake() + [
            .factory { context, _, _, _ in
                #expect(context.messages.count(where: { $0.role == .user }) == 2, "this is the manual run")
                return fauxAssistantMessage("Manual run.")
            },
        ])
        let session = try await Self.session(home, faux)
        let recorded = try await StopTests.Recorded(session)
        let beforeWait = PendingResumeBarrier()
        let agent = await session.agent
        let unsubscribe = agent.subscribe { event, _ in
            guard atFailure, case let .messageEnd(.assistant(reply)) = event, reply.stopReason == .error else { return }
            await beforeWait.enter()
        }
        defer {
            unsubscribe()
            Task { await beforeWait.release() }
        }
        try await session.prompt("Hi")
        #expect(await recorded.wait { events in
            atFailure ? events.contains(where: Self.isError) : Self.hasScheduledContinuation(events)
        })
        if atFailure {
            // Hold kwwk's final event after the session recorded the error,
            // before the run can register a continuation wait. The reader
            // send owns the supersede flag before releasing that boundary.
            await beforeWait.waitUntilEntered()
            let send = Task { try await session.prompt("Continue manually") }
            #expect(await recorded.wait { events in
                events.contains { event in
                    if case let .pendingQueue(messages, _) = event {
                        return messages.contains { $0.text == "Continue manually" }
                    }
                    return false
                }
            })
            await beforeWait.release()
            try await send.value
        } else {
            try await session.prompt("Continue manually")
        }
        await session.waitForIdle()
        #expect(faux.state.callCount == 4)
        let transcript = try await session.log.readTranscript()
        #expect(transcript.count(where: { $0.role == .user }) == 2)
        #expect(transcript.contains { message in
            if case let .assistant(reply) = message { return reply.content == [fauxText("Manual run.")] }
            return false
        })
        await session.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `a duplicate prompt does not supersede recovery or duplicate the model input`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses(Self.exhaustedHandshake() + [.message(fauxAssistantMessage("Recovered."))])
        let session = try await Self.session(home, faux)
        await session.setNetworkRetryDelayForTesting(.milliseconds(200))
        let recorded = try await StopTests.Recorded(session)
        let id = UUID()
        try await session.prompt("Hi", messageID: id)
        #expect(await recorded.wait(until: Self.hasScheduledContinuation))
        try await session.prompt("Hi", messageID: id)
        await session.waitForIdle()
        #expect(faux.state.callCount == 4)
        let transcript = try await session.log.readTranscript()
        #expect(transcript.count(where: { $0.role == .user }) == 1)
        #expect(transcript.last?.role == .assistant)
        await session.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `manual queue resume supersedes recovery and dispatches the waiting source message`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses(Self.exhaustedHandshake() + [
            .factory { context, _, _, _ in
                #expect(context.messages.count(where: { $0.role == .user }) == 2)
                return fauxAssistantMessage("Queued run.")
            },
        ])
        let session = try await Self.session(home, faux)
        let recorded = try await StopTests.Recorded(session)
        try await session.prompt("Hi")
        #expect(await recorded.wait(until: Self.hasScheduledContinuation))
        try await session.prompt("Next", from: ConversationSender(sessionID: "source-test"))
        try await session.manageQueue(.init(sessionID: session.id, action: .resume))
        await session.waitForIdle()
        #expect(faux.state.callCount == 4)
        let transcript = try await session.log.readTranscript()
        #expect(transcript.count(where: { $0.role == .user }) == 2)
        await session.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `a write already executed before a failed request is not executed again`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([
            .message(fauxAssistantMessage(blocks: [
                fauxToolCall(name: "file_create", arguments: [
                    "reason": "Create it once", "path": "once.txt", "content": "Created once.\n",
                ], id: "once"),
            ], stopReason: .toolUse)),
        ] + Self.exhaustedHandshake() + [
            .factory { context, _, _, _ in
                #expect(context.messages.count(where: { message in
                    if case let .toolResult(result) = message { return result.toolCallId == "once" && !result.isError }
                    return false
                }) == 1)
                #expect(context.messages.count(where: { $0.role == .user }) == 1)
                return fauxAssistantMessage("Created.")
            },
        ])
        let session = try await Self.session(home, faux)
        await session.setNetworkRetryDelayForTesting(.milliseconds(20))
        let events = try await Self.events(of: session, prompt: "Create the file once")
        #expect(events.count(where: Self.isCall) == 1)
        #expect(try home.read("once.txt") == "Created once.\n")
        #expect(events.contains(.messageFinished(text: "Created.")))
        #expect(events.last == .finished(reason: .completed))
        await session.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `a persistence failure while removing the failed tail prevents another request`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses(Self.exhaustedHandshake() + [.message(fauxAssistantMessage("Must not run."))])
        let session = try await Self.session(home, faux)
        await session.setNetworkRetryDelayForTesting(.milliseconds(20))
        let transcript = session.log.directory.appendingPathComponent("transcript.json")
        // The request's error is already committed before this subscriber
        // runs. Turn the legacy transcript destination into an I/O failure.
        let agent = await session.agent
        let unsubscribe = agent.subscribe { event, _ in
            guard case let .messageEnd(.assistant(reply)) = event, reply.stopReason == .error else { return }
            try? FileManager.default.createDirectory(at: transcript, withIntermediateDirectories: false)
        }
        defer { unsubscribe() }
        let events = try await Self.events(of: session, prompt: "Hi")
        #expect(faux.state.callCount == 3)
        #expect(events.last == .finished(reason: .failed))
        await session.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func `a non-network creation failure is not continued`() async throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([
            .factory { _, _, _, _ in throw CocoaError(.fileNoSuchFile) },
            .message(fauxAssistantMessage("Must not run.")),
        ])
        let session = try await Self.session(home, faux)
        await session.setNetworkRetryDelayForTesting(.milliseconds(20))
        let events = try await Self.events(of: session, prompt: "Hi")
        #expect(faux.state.callCount == 1)
        #expect(!events.contains(.reconnecting))
        #expect(events.last == .finished(reason: .failed))
        await session.close()
    }

    // MARK: - A localized error with no structured failure

    @Test(arguments: [
        NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
        NSURLErrorCannotConnectToHost, NSURLErrorTimedOut,
    ])
    func `a bare localized connectivity sentence is recognized`(code: Int) {
        let text = NSError(domain: NSURLErrorDomain, code: code).localizedDescription
        let generic = NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown).localizedDescription
        guard text != generic else { return } // A generic Foundation message is no evidence.
        let failure = ProviderFailure(message: text)
        #expect(NetworkRecovery.namesLostConnection(failure))
        #expect(NetworkRecovery.isLostConnection(failure))
    }

    @Test
    func `structured failures and a provider refusal outrank localized connection prose`() {
        let lost = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost).localizedDescription
        let certificate = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted).localizedDescription
        #expect(!NetworkRecovery.namesLostConnection(ProviderFailure(message: certificate)))
        for failure in [
            ProviderFailure(message: lost, shouldRetry: false),
            ProviderFailure(message: lost, httpStatus: 401),
            ProviderFailure(message: lost, providerCode: "insufficient_quota"),
            ProviderFailure(message: lost, rawStopReason: "content_filter"),
            ProviderFailure(message: lost, transportDomain: NSURLErrorDomain, transportCode: NSURLErrorServerCertificateUntrusted),
        ] {
            #expect(!NetworkRecovery.isLostConnection(failure))
        }
        #expect(!NetworkRecovery.namesLostConnection(ProviderFailure(message: "")))
        #expect(!NetworkRecovery.namesLostConnection(ProviderFailure(message: "The build could not be started.")))
        #expect(!NetworkRecovery.isFailedHandshake(ProviderFailure(
            message: lost, transportDomain: NSURLErrorDomain, transportCode: NSURLErrorSecureConnectionFailed, shouldRetry: false,
        )))
    }

    @Test(.timeLimit(.minutes(1)))
    func `an unclassified localized sentence continues without resubmitting user input`() async throws {
        let text = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost).localizedDescription
        // English Foundation prose is already retried by kwwk. The handshake
        // tests above cover session recovery there without its long backoff.
        guard !ProviderFailure(message: text).isRetryable,
              NetworkRecovery.namesLostConnection(ProviderFailure(message: text)) else { return }
        let home = try TemporaryHome()
        defer { home.remove() }
        let faux = await registerFauxProvider()
        defer { faux.unregister() }
        faux.setResponses([
            .message(fauxAssistantMessage(blocks: [], stopReason: .error, errorMessage: text)),
            .message(fauxAssistantMessage("Recovered.")),
        ])
        let session = try await Self.session(home, faux)
        await session.setNetworkRetryDelayForTesting(.milliseconds(20))
        let events = try await Self.events(of: session, prompt: "Hi")
        #expect(faux.state.callCount == 2)
        #expect(events.last == .finished(reason: .completed))
        let transcript = try await session.log.readTranscript()
        #expect(transcript.count(where: { $0.role == .user }) == 1)
        await session.close()
    }

    // MARK: - kwwk continuation history and inline tool effects

    @Test
    func `discarding a failed tail preserves user input settled results and tool declarations`() {
        let input = Message.user(UserMessage(text: "Create once", timestamp: 1))
        let call = ToolCall(id: "once", name: "file_create", arguments: .object([:]))
        let settled = Message.assistant(Self.message([.toolCall(call)], stopReason: .toolUse))
        let result = Message.toolResult(ToolResultMessage(toolCallId: "once", toolName: "file_create", content: []))
        let failed = Message.assistant(Self.failure(NSURLErrorSecureConnectionFailed).final)
        let declaration = Message.system(SystemMessage())
        let kept = NetworkRecovery.continuationMessages(afterFailureIn: [input, settled, result, failed, declaration])
        #expect(kept == [input, settled, result, declaration])
        #expect(NetworkRecovery.continuationMessages(afterFailureIn: [input]) == nil)
        #expect(NetworkRecovery.continuationMessages(afterFailureIn: [input], allowUserTail: true) == [input])
        #expect(NetworkRecovery.continuationMessages(afterFailureIn: [input, settled], allowUserTail: true) == nil)
        #expect(NetworkRecovery.continuationMessages(afterFailureIn: [input, failed]) == [input])
        #expect(NetworkRecovery.continuationMessages(afterFailureIn: [input, .assistant(Self.message([]))]) == nil)
    }

    @Test
    func `an inline tool result preserves its failed assistant and an unpaired inline effect cannot replay`() {
        let input = Message.user(UserMessage(text: "Create once", timestamp: 1))
        let call = ToolCall(id: "inline", name: "file_create", arguments: .object([:]), cursorExecResolved: true)
        let failed = Message.assistant(Self.message([.toolCall(call)], stopReason: .error))
        let result = Message.toolResult(ToolResultMessage(toolCallId: "inline", toolName: "file_create", content: []))
        let messages = [input, failed, result]
        #expect(NetworkRecovery.continuationMessages(afterFailureIn: messages) == messages)
        #expect(ForkContext.hasCompleteToolResults(messages))
        #expect(NetworkRecovery.continuationMessages(afterFailureIn: [input, failed]) == nil)
        #expect(NetworkRecovery.continuationMessages(afterFailureIn: []) == nil)
    }
}
