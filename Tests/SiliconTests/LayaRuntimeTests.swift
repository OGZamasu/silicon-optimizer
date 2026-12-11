import Foundation
import Testing
@testable import SiliconControl
@testable import SiliconRuntime

// MARK: - A sidecar that is not a model

/// A stand-in for `laya_sidecar.py` that speaks the same protocol and loads nothing.
///
/// Every one of these tests drives a **real child process over real pipes** — which is the
/// half of the lane most likely to be wrong, and the half a mock would not exercise at all.
/// What it does not do is load 800 MB of weights or touch the network: the script answers
/// from a script, so the crash path, the restart, the timeout and the protocol are all
/// testable in milliseconds.
struct FakeSidecar {
    let directory: URL
    let script: URL

    /// - Parameter behaviour: `ok` answers everything; `dieOnRequest` exits after the
    ///   ready line; `wrongID` answers somebody else's question; `hang` never answers;
    ///   `notInstalled` refuses at load the way a missing `laya_mlx` does; `closesInput`
    ///   closes its end of stdin after the ready line and stays alive, so the next write
    ///   finds no reader — what a sidecar that has just died looks like to the pipe, held
    ///   still long enough to hit every time; `closesOutput` takes one request, closes
    ///   stdout and exits 9 half a second later — a death whose pipe closes before the
    ///   process is reaped, the order that used to be mistaken for a timeout; `slowStart`
    ///   answers like `ok` but takes half a second to say it is ready, the way a real load
    ///   takes long enough for a second decision to arrive in the middle of it.
    init(_ behaviour: String = "ok") throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("laya-fake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        script = directory.appendingPathComponent("fake_sidecar.py")
        try Self.source(behaviour).write(to: script, atomically: true, encoding: .utf8)
    }

    func clean() { try? FileManager.default.removeItem(at: directory) }

    var configuration: LayaSidecar.Configuration {
        .init(
            python: URL(fileURLWithPath: "/usr/bin/python3"), script: script,
            checkpoint: .english, environment: [:], batchSize: 16, cachePrompts: true,
            requestTimeout: 2, startTimeout: 10
        )
    }

    /// Deliberately plain Python 3 with no imports beyond the standard library, so it runs
    /// on the system interpreter every Mac has and needs nothing installed.
    static func source(_ behaviour: String) -> String {
        """
        import json, os, sys, time
        hello = json.loads(sys.stdin.readline())
        # One line per process start, beside the script itself — so a test can tell a
        # restart from a process that just kept answering, without the production code
        # needing to plumb a test-only environment variable through to get here.
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "starts.log"), "a") as f:
            f.write("1\\n")
        behaviour = \(behaviour.debugDescription)
        if behaviour == "slowStart":
            time.sleep(0.5)
        if behaviour == "notInstalled":
            print(json.dumps({"id": hello.get("id"), "ok": False,
                              "kind": "not_installed", "error": "No module named laya_mlx"}),
                  flush=True)
            sys.exit(3)
        print(json.dumps({"id": hello.get("id"), "ok": True, "op": "ready",
                          "protocol": 1, "model": hello.get("model"),
                          "revision": hello.get("revision"), "version": "0.1.0",
                          "load_ms": 1.0, "peak_memory_bytes": 842602004}), flush=True)
        if behaviour == "dieOnRequest":
            sys.stdin.readline()
            sys.exit(9)
        if behaviour == "closesInput":
            os.close(0)
            time.sleep(30)
            sys.exit(0)
        if behaviour == "closesOutput":
            sys.stdin.readline()
            os.close(1)
            time.sleep(0.5)
            os._exit(9)
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            request = json.loads(line)
            if request.get("op") == "shutdown":
                print(json.dumps({"id": request.get("id"), "ok": True}), flush=True)
                sys.exit(0)
            if behaviour == "hang":
                time.sleep(30)
                continue
            rid = "somebody-else" if behaviour == "wrongID" else request.get("id")
            answers = {}
            for name, q in (request.get("questions") or {}).items():
                kind = q.get("type")
                if kind == "choice":
                    labels = sorted((q.get("criteria") or {}).keys()) or ["a"]
                    probs = {l: round(1.0 / len(labels), 4) for l in labels}
                    probs[labels[0]] = round(1.0 - sum(list(probs.values())[1:]), 4)
                    answers[name] = {"type": "choice", "confidence": 0.9,
                                     "action": {"act_probability": 1.0},
                                     "choice": labels[0], "probabilities": probs}
                elif kind == "score":
                    levels = q.get("criteria") or ["a", "b"]
                    probs = {str(i): round(1.0 / len(levels), 4) for i in range(len(levels))}
                    answers[name] = {"type": "score", "confidence": 0.4,
                                     "action": {"act_probability": 1.0}, "score": 1.5,
                                     "legend": {str(i): str(v) for i, v in enumerate(levels)},
                                     "probabilities": probs}
                else:
                    answers[name] = {"type": "noul", "confidence": 0.9,
                                     "action": {"act_probability": 1.0}, "noul": 0.0975}
            print(json.dumps({"id": rid, "ok": True, "model": hello.get("model"),
                              "answers": answers,
                              "usage": {"input_tokens": 253, "output_tokens": 0},
                              "latency_ms": 23.4,
                              "per_question_ms": 23.4 / max(1, len(answers)),
                              "peak_memory_bytes": 967_000_000}), flush=True)
        """
    }
}

@Suite("The Laya sidecar")
struct LayaSidecarTests {

    @Test func itLoadsOnceAndThenAnswersManyQuestions() async throws {
        let fake = try FakeSidecar()
        defer { fake.clean() }
        let sidecar = LayaSidecar(
            configuration: fake.configuration, registry: ChildProcessRegistry()
        )
        let ready = try await sidecar.start()
        #expect(ready.model == LayaCheckpoint.english.repository)
        #expect(ready.revision == LayaCheckpoint.english.revision, "pinned to a commit")

        // Three requests down one process: the point of a sidecar over the library's own
        // one-shot CLI is that the model is loaded once, not once per question.
        for _ in 0..<3 {
            let response = try await sidecar.decide(
                state: "a state", questions: ["q": ["type": "noul", "instructions": "?"]]
            )
            #expect(response.answers["q"]?.noul == 0.0975)
            #expect(response.perQuestionMS != nil, "it reports what it measured")
        }
        #expect(await sidecar.isRunning)
        await sidecar.stop()
        #expect(await sidecar.isRunning == false)
    }

    /// The concurrency bug this fix targets: two callers close together must not cross
    /// wires. `LayaLineReader` used to hold a single pending continuation, so a second
    /// `decide()` arriving before the first had read its answer stole that continuation —
    /// the first caller then hung until its own 30s timeout, which tore the whole sidecar
    /// down for both of them. Eight abilities share one runtime, so this is not exotic.
    ///
    /// Two requests with different criteria, dispatched at the same time: if either
    /// serialization is missing, the likely failure is either a `protocolBroken` throw (an
    /// answer's id does not match the request that is reading it) or an answer that quietly
    /// belongs to the other question — either way this test catches it, because the two
    /// requests are built to have different, checkable answers.
    @Test func concurrentDecisionsEachGetTheirOwnAnswerAndTheSidecarStartsOnce() async throws {
        let fake = try FakeSidecar("ok")
        defer { fake.clean() }
        let sidecar = LayaSidecar(
            configuration: fake.configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()

        async let first = sidecar.decide(
            state: "state one",
            questions: ["q": ["type": "choice", "instructions": "?",
                              "criteria": ["alpha": "one", "beta": "two"]]]
        )
        async let second = sidecar.decide(
            state: "state two",
            questions: ["q": ["type": "choice", "instructions": "?",
                              "criteria": ["gamma": "three", "delta": "four"]]]
        )
        let (firstResponse, secondResponse) = try await (first, second)

        // The fake always picks the alphabetically first label in *that request's own*
        // criteria — so a correct answer here is proof the two requests were not mixed up.
        #expect(firstResponse.answers["q"]?.choice == "alpha")
        #expect(secondResponse.answers["q"]?.choice == "delta")
        // Neither request's timeout fired and tore the process down to get here.
        #expect(await sidecar.isRunning)

        let startsLog = fake.directory.appendingPathComponent("starts.log")
        let starts = (try? String(contentsOf: startsLog, encoding: .utf8)) ?? ""
        #expect(starts.split(separator: "\n").count == 1, "the sidecar was started once")
    }

    /// The crash path: it dies mid-conversation, and the error says so with the status
    /// rather than becoming a decode failure or a hang.
    @Test func aSidecarThatDiesIsReportedAsADeath() async throws {
        let fake = try FakeSidecar("dieOnRequest")
        defer { fake.clean() }
        let sidecar = LayaSidecar(
            configuration: fake.configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()
        do {
            _ = try await sidecar.decide(
                state: "s", questions: ["q": ["type": "noul", "instructions": "?"]]
            )
            Issue.record("a dead sidecar answered")
        } catch let error as LayaSidecarError {
            guard case .died = error else {
                Issue.record("expected a death, got \(error)")
                return
            }
            #expect(error.deservesRestart, "a death is the one failure worth retrying")
        }
    }

    /// And the restart: the lane above gets exactly one, then reports.
    ///
    /// Driven through `LayaLane` rather than the sidecar, because the retry is the lane's
    /// decision — only it knows whether the retry has been spent.
    ///
    /// Counts the fake process's own starts rather than only checking that *something* was
    /// thrown: deleting the retry block entirely still throws on the very first failure, so
    /// a test that only asserted `throws` passed just as well with no retry at all. A
    /// mutation that removes the retry has to fail *this*, on the starts count.
    @Test func theLaneRestartsOnceAndThenReportsTheSecondFailure() async throws {
        let fake = try FakeSidecar("dieOnRequest")
        defer { fake.clean() }
        let runtime = LayaRuntime()
        let library = fake.directory
        // A fake environment laid out exactly the way `sidecar(for:)` expects one —
        // `library/Engine Cache/laya-env/bin/python3` — symlinked to the system
        // interpreter. Without this, `LayaSidecar.start()` refuses at "python is missing"
        // before the `dieOnRequest` script ever runs even once, which is a different
        // failure from the one this test is named for. A *copy* of `/usr/bin/python3`
        // will not do here: macOS kills it on launch (signature validation tied to its
        // original path), where a symlink to it runs the original binary and passes.
        let bin = LayaRuntime.environmentDirectory(library: library).appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: bin.appendingPathComponent("python3"),
            withDestinationURL: URL(fileURLWithPath: "/usr/bin/python3")
        )
        await runtime.configure(library: { library }, script: { fake.script })
        let lane = LayaLane(runtime: runtime, checkpoint: { .english })
        await #expect(throws: (any Error).self) {
            _ = try await lane.decide(.fixture())
        }
        let startsLog = fake.directory.appendingPathComponent("starts.log")
        let starts = (try? String(contentsOf: startsLog, encoding: .utf8)) ?? ""
        #expect(
            starts.split(separator: "\n").count == 2,
            "one start for the first failure, one for the retry — not fewer, not a loop"
        )
    }

    /// The death `aSidecarThatDiesIsReportedAsADeath` names, in the order that made it flaky:
    /// the answer pipe closes while `isRunning` is still true, because the child has not
    /// been reaped yet. That is a death with an exit status, worth the lane's one restart —
    /// not a timeout, which gets none.
    @Test func anOutputThatClosesBeforeTheReapIsADeathWithItsStatus() async throws {
        let fake = try FakeSidecar("closesOutput")
        defer { fake.clean() }
        let sidecar = LayaSidecar(
            configuration: fake.configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()
        do {
            _ = try await sidecar.decide(
                state: "s", questions: ["q": ["type": "noul", "instructions": "?"]]
            )
            Issue.record("a sidecar with no output answered")
        } catch let error as LayaSidecarError {
            guard case .died(let status, _) = error else {
                Issue.record("expected a death, got \(error)")
                return
            }
            #expect(status == 9)
            #expect(error.deservesRestart)
        }
        #expect(await sidecar.isRunning == false)
    }

    /// A write to a sidecar that is no longer reading must come back as an error, not as
    /// SIGPIPE — whose default action ends this process, which in the app is the whole of
    /// Silicon Optimizer. Without the fix this test does not fail, it kills the test run.
    ///
    /// Both writes are covered: the question, and the polite shutdown line `stop()` sends to
    /// a process that still looks alive, which is how the suite used to die at random when
    /// a `dieOnRequest` sidecar exited a moment before `isRunning` noticed.
    @Test func writingToASidecarThatStoppedReadingIsADeathNotASignal() async throws {
        let fake = try FakeSidecar("closesInput")
        defer { fake.clean() }
        let sidecar = LayaSidecar(
            configuration: fake.configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()
        #expect(await sidecar.isRunning, "alive, but no longer reading")
        do {
            _ = try await sidecar.decide(
                state: "s", questions: ["q": ["type": "noul", "instructions": "?"]]
            )
            Issue.record("a sidecar that cannot read the question answered it")
        } catch let error as LayaSidecarError {
            guard case .died = error else {
                Issue.record("expected a death, got \(error)")
                return
            }
            #expect(error.deservesRestart)
        }
        await sidecar.stop()
        #expect(await sidecar.isRunning == false)
    }

    @Test func aMissingPackageSaysSoRatherThanFailingToParse() async throws {
        let fake = try FakeSidecar("notInstalled")
        defer { fake.clean() }
        let sidecar = LayaSidecar(
            configuration: fake.configuration, registry: ChildProcessRegistry()
        )
        do {
            try await sidecar.start()
            Issue.record("an environment without laya-mlx started")
        } catch let error as LayaSidecarError {
            guard case .notInstalled = error else {
                Issue.record("expected notInstalled, got \(error)")
                return
            }
            #expect(!error.deservesRestart, "restarting would fail identically")
        }
    }

    /// A sidecar that has wedged is torn down rather than left to desynchronise every
    /// request after it.
    @Test func aRequestThatNeverComesBackTimesOutAndTearsTheProcessDown() async throws {
        let fake = try FakeSidecar("hang")
        defer { fake.clean() }
        var configuration = fake.configuration
        configuration.requestTimeout = 0.5
        let sidecar = LayaSidecar(
            configuration: configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()
        do {
            _ = try await sidecar.decide(
                state: "s", questions: ["q": ["type": "noul", "instructions": "?"]]
            )
            Issue.record("a hung sidecar answered")
        } catch let error as LayaSidecarError {
            guard case .timedOut = error else {
                Issue.record("expected a timeout, got \(error)")
                return
            }
        }
        #expect(await sidecar.isRunning == false, "a wedged process is not kept")
    }

    /// An answer carrying somebody else's id means the process is not the one we think it
    /// is. Torn down rather than guessed at.
    @Test func anAnswerToTheWrongQuestionIsRefused() async throws {
        let fake = try FakeSidecar("wrongID")
        defer { fake.clean() }
        let sidecar = LayaSidecar(
            configuration: fake.configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()
        do {
            _ = try await sidecar.decide(
                state: "s", questions: ["q": ["type": "noul", "instructions": "?"]]
            )
            Issue.record("a mismatched answer was accepted")
        } catch let error as LayaSidecarError {
            guard case .protocolBroken = error else {
                Issue.record("expected protocolBroken, got \(error)")
                return
            }
        }
        #expect(await sidecar.isRunning == false)
    }

    @Test func aMissingInterpreterAndAMissingScriptEachSayWhichOneItWas() async throws {
        let fake = try FakeSidecar()
        defer { fake.clean() }
        var noPython = fake.configuration
        noPython.python = URL(fileURLWithPath: "/nowhere/python3")
        await #expect(throws: LayaSidecarError.pythonMissing("/nowhere/python3")) {
            try await LayaSidecar(
                configuration: noPython, registry: ChildProcessRegistry()
            ).start()
        }
        var noScript = fake.configuration
        noScript.script = fake.directory.appendingPathComponent("gone.py")
        await #expect(throws: LayaSidecarError.scriptMissing(noScript.script.path)) {
            try await LayaSidecar(
                configuration: noScript, registry: ChildProcessRegistry()
            ).start()
        }
    }
}

// MARK: - A sidecar that stopped reading, through the router

/// The same dead pipe, one level up: the lane has to report it as a failure the router can
/// route around, and an ability the owner pinned away from the cloud must still not reach
/// it. The Laya lane here is the real one, over a real (fake) sidecar and a library laid out
/// the way the install check expects, so the router's own readiness check picks it.
@Suite("A Laya sidecar that stopped reading, through the router", .serialized)
struct LayaStoppedReadingRoutingTests {

    enum Scenario: String, CaseIterable, Sendable {
        case alwaysLocalWithAFreeLaneBehind, alwaysLocalAlone, off
    }

    @Test(arguments: Scenario.allCases)
    func itIsALaneFailureThatFallsThroughAndNeverReachesJev(scenario: Scenario) async throws {
        let fake = try FakeSidecar("closesInput")
        defer { fake.clean() }
        let runtime = try await Self.installedRuntime(for: fake)
        let harness = JevHarness()
        defer { harness.clean() }
        let jevRequests = JevRequestCounter()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountingJevProtocol.self]
        CountingJevProtocol.counter = jevRequests
        // Jev fully on — keyed, enabled, in budget — so only the owner's pin keeps it out.
        await harness.configure(session: URLSession(configuration: configuration))
        try await harness.enable()
        let oneToken = CountingLane(.oneToken)
        let router = DecisionRouter(service: harness.service)
        await router.register(LayaLane(runtime: runtime, checkpoint: { .english }))
        if scenario == .alwaysLocalWithAFreeLaneBehind { await router.register(oneToken) }
        try await harness.service.update {
            $0.laneOverrides[.decideTool] = scenario == .off ? .off : .alwaysLocal
        }
        let questions = ControlAPI.DecideRequest.fixture().questions

        switch scenario {
        case .alwaysLocalWithAFreeLaneBehind:
            let response = try await router.decide(
                .decideTool, state: .string("s"), questions: questions
            )
            #expect(response.provider == DecisionLaneID.oneToken.wireName)
            #expect(await oneToken.count() == 1)
        case .alwaysLocalAlone:
            do {
                _ = try await router.decide(.decideTool, state: .string("s"), questions: questions)
                Issue.record("a sidecar that cannot read answered")
            } catch let error as LayaSidecarError {
                guard case .died = error else {
                    Issue.record("expected the sidecar to be reported stopped, got \(error)")
                    return
                }
            }
        case .off:
            await #expect(throws: JevError.disabled(.decideTool)) {
                _ = try await router.decide(.decideTool, state: .string("s"), questions: questions)
            }
        }

        let startsLog = fake.directory.appendingPathComponent("starts.log")
        let starts = ((try? String(contentsOf: startsLog, encoding: .utf8)) ?? "")
            .split(separator: "\n").count
        // Laya was asked, got its one restart, and failed again — or, switched off, was
        // never started at all.
        #expect(starts == (scenario == .off ? 0 : 2))
        #expect(jevRequests.value == 0, "\(scenario.rawValue) reached the paid lane")
        await runtime.unload()
    }

    /// A model library laid out the way `LayaRuntime` checks for an install, with the fake
    /// standing in for the driver script: the interpreter a symlink to the system one (a
    /// copy is killed at launch), an empty `laya_mlx` package and an empty weights file.
    static func installedRuntime(
        for fake: FakeSidecar, idleUnloadAfter: TimeInterval = LayaRuntime.idleUnloadSeconds
    ) async throws -> LayaRuntime {
        let manager = FileManager.default
        let library = fake.directory
        let environment = LayaRuntime.environmentDirectory(library: library)
        let bin = environment.appendingPathComponent("bin")
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        try manager.createSymbolicLink(
            at: bin.appendingPathComponent("python3"),
            withDestinationURL: URL(fileURLWithPath: "/usr/bin/python3")
        )
        let package = environment.appendingPathComponent("lib/python3/site-packages/laya_mlx")
        try manager.createDirectory(at: package, withIntermediateDirectories: true)
        #expect(manager.createFile(
            atPath: package.appendingPathComponent("__init__.py").path, contents: Data()
        ))
        let snapshot = LayaRuntime.checkpointDirectory(
            .english, hubCache: LayaRuntime.hubCacheDirectory(library: library)
        ).appendingPathComponent("snapshots/\(LayaCheckpoint.english.revision)")
        try manager.createDirectory(at: snapshot, withIntermediateDirectories: true)
        #expect(manager.createFile(
            atPath: snapshot.appendingPathComponent("model.safetensors").path, contents: Data()
        ))
        let runtime = LayaRuntime(idleUnloadAfter: idleUnloadAfter)
        await runtime.configure(library: { library }, script: { fake.script })
        #expect(await runtime.installation(checkpoint: .english).isInstalled)
        return runtime
    }
}

// MARK: - One sidecar, and not forever

/// The runtime's two promises about memory: one resident checkpoint however many decisions
/// arrive at once, and none at all once it has gone unused for long enough.
@Suite("The Laya runtime's one sidecar")
struct LayaRuntimeResidencyTests {

    private func starts(_ fake: FakeSidecar) -> Int {
        let log = fake.directory.appendingPathComponent("starts.log")
        return ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
            .split(separator: "\n").count
    }

    /// Two abilities asking while nothing is loaded — the ordinary case after launch or an
    /// idle unload. Both used to find no sidecar and start one each; the second replaced the
    /// first in the runtime, and the first went on holding its gigabyte, unreachable, until
    /// the app quit.
    @Test func twoColdDecisionsAtOnceShareOneSidecar() async throws {
        let fake = try FakeSidecar("slowStart")
        defer { fake.clean() }
        let runtime = try await LayaStoppedReadingRoutingTests.installedRuntime(for: fake)
        let lane = LayaLane(runtime: runtime, checkpoint: { .english })

        async let first = lane.decide(.fixture("first"))
        async let second = lane.decide(.fixture("second"))
        let (one, two) = try await (first, second)

        #expect(one.answers["first"] != nil)
        #expect(two.answers["second"] != nil)
        #expect(starts(fake) == 1, "one process for both decisions, not one each")
        await runtime.unload()
    }

    /// The idle rule applied by itself. `unloadIfIdle` existed, and nothing called it.
    @Test func aCheckpointNobodyUsesIsReleasedWithoutAnyoneAsking() async throws {
        let fake = try FakeSidecar()
        defer { fake.clean() }
        let runtime = try await LayaStoppedReadingRoutingTests.installedRuntime(
            for: fake, idleUnloadAfter: 0.3
        )
        let sidecar = try await runtime.sidecar(for: .english)
        #expect(await runtime.isLoaded)

        // Generous, because the suite shares the machine: slow is fine, never is the bug.
        for _ in 0..<400 {
            if await runtime.isLoaded == false { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(await runtime.isLoaded == false, "still resident after going idle")
        #expect(await sidecar.isRunning == false, "the process went with it")
    }

    /// And measured from the last use, not from the load, against this runtime's own
    /// interval — the one the sweep is scheduled by. Asked with explicit clocks, so a
    /// machine that stalls cannot make it pass or fail.
    @Test func idlenessIsMeasuredFromTheLastUse() async throws {
        let fake = try FakeSidecar()
        defer { fake.clean() }
        let runtime = try await LayaStoppedReadingRoutingTests.installedRuntime(
            for: fake, idleUnloadAfter: 600
        )
        let lane = LayaLane(runtime: runtime, checkpoint: { .english })
        _ = try await lane.decide(.fixture())
        let loaded = Date()
        try await Task.sleep(for: .seconds(1))
        _ = try await lane.decide(.fixture())

        // Past the interval counted from the load, inside it counted from the second use.
        #expect(await runtime.unloadIfIdle(now: loaded.addingTimeInterval(600.5)) == false)
        #expect(await runtime.unloadIfIdle(now: Date().addingTimeInterval(601)))
        #expect(await runtime.isLoaded == false)
        #expect(starts(fake) == 1)
    }

    /// A lane keeps the sidecar it was handed for the whole request. An unload landing in
    /// between — a checkpoint switch, Laya switched off, an install — used to leave that
    /// sidecar free to start a process of its own when the request reached it: a gigabyte
    /// the runtime no longer referenced, never idle-unloaded, alive until quit.
    @Test func aSidecarHeldAcrossAnUnloadDoesNotStartAProcessOfItsOwn() async throws {
        let fake = try FakeSidecar()
        defer { fake.clean() }
        let runtime = try await LayaStoppedReadingRoutingTests.installedRuntime(for: fake)
        let held = try await runtime.sidecar(for: .english)
        await runtime.unload()

        do {
            _ = try await held.decide(
                state: "x", questions: ["q": ["type": "noul", "instructions": "Is this true?"]]
            )
            Issue.record("a sidecar the runtime had let go answered, from a process of its own")
        } catch let error as LayaSidecarError {
            // The one kind of failure the lane retries — through the runtime.
            #expect(error.deservesRestart)
        }
        #expect(await held.isRunning == false)
        #expect(await runtime.isLoaded == false)
        #expect(starts(fake) == 1, "nothing started behind the runtime's back")
    }

    /// No owner action at all: two decisions share a sidecar that dies on its first request,
    /// and each lane takes its one retry. The first retry replaced the dead sidecar through
    /// the runtime; the second decision, queued on the dead one, restarted it itself — and
    /// its retry's unconditional unload could stop the healthy replacement the first was
    /// using. Both decisions still succeeded, so nothing looked wrong: the only sign was a
    /// second Laya process in Activity Monitor, in 11 of 12 runs.
    @Test func concurrentRetriesAfterADeathLeaveOneProcess() async throws {
        for _ in 0..<6 {
            let fake = try FakeSidecar("slowStart")
            defer { fake.clean() }
            // Every start logs its pid, and the first process dies on its first request.
            let source = FakeSidecar.source("slowStart")
                .replacingOccurrences(
                    of: "f.write(\"1\\n\")", with: "f.write(str(os.getpid()) + \"\\n\")"
                )
                .replacingOccurrences(
                    of: "if behaviour == \"dieOnRequest\":",
                    with: """
                    marker = os.path.join(os.path.dirname(os.path.abspath(__file__)), "died-once")
                    if not os.path.exists(marker):
                        open(marker, "w").close()
                        sys.stdin.readline()
                        sys.exit(9)
                    if behaviour == "dieOnRequest":
                    """
                )
            try source.write(to: fake.script, atomically: true, encoding: .utf8)
            let runtime = try await LayaStoppedReadingRoutingTests.installedRuntime(for: fake)
            let lane = LayaLane(runtime: runtime, checkpoint: { .english })

            async let first = lane.decide(.fixture("first"))
            async let second = lane.decide(.fixture("second"))
            let (one, two) = try await (first, second)
            #expect(one.answers["first"] != nil && two.answers["second"] != nil)

            let pids = ((try? String(
                contentsOf: fake.directory.appendingPathComponent("starts.log"), encoding: .utf8
            )) ?? "").split(separator: "\n").compactMap { Int32($0) }
            #expect(pids.count >= 2, "the fake did not die and restart")
            // A retired process is asked to exit and may take a moment; one that nothing
            // stops never goes.
            var alive = pids.filter { kill($0, 0) == 0 }
            for _ in 0..<150 where alive.count > 1 {
                try await Task.sleep(for: .milliseconds(20))
                alive = pids.filter { kill($0, 0) == 0 }
            }
            #expect(alive.count == 1, "\(alive.count) Laya processes for one runtime")
            #expect(await runtime.isLoaded)
            await runtime.unload()
            for pid in pids { kill(pid, SIGKILL) }
        }
    }
}

private final class JevRequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// Stands in for TypeSafe. Counts, and fails, every request that reaches it.
private final class CountingJevProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var counter: JevRequestCounter?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.counter?.increment()
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }

    override func stopLoading() {}
}

// MARK: - Install and locations

@Suite("The Laya install")
struct LayaInstallTests {

    private func scratch() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("laya-install-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A stand-in for `pip`, driven through the same `Process`-spawning code
    /// `LayaRuntime.install()` actually uses. `download` writes a wheel of the given bytes
    /// wherever `--dest` says, exactly as `pip download --no-deps` would; `install` only
    /// leaves a marker beside itself — which is how the mismatch test below proves that
    /// step never ran on a wheel that failed verification.
    /// Stands in for an environment's Python: `-m pip install` leaves the same marker the
    /// fake pip does, and anything else fails.
    private func writeFakePython(at url: URL) throws {
        let source = """
            #!/bin/sh
            if [ "$1" = "-m" ] && [ "$2" = "pip" ] && [ "$3" = "install" ]; then
                echo installed >> "$(dirname "$0")/pip-install.marker"
                exit 0
            fi
            exit 1
            """
        try source.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func writeFakePip(at url: URL, wheelContents: String) throws {
        let source = """
            #!/usr/bin/python3
            import os, sys
            args = sys.argv[1:]
            here = os.path.dirname(os.path.abspath(__file__))
            if args and args[0] == "download":
                dest = None
                for i, a in enumerate(args):
                    if a == "--dest" and i + 1 < len(args):
                        dest = args[i + 1]
                os.makedirs(dest, exist_ok=True)
                with open(os.path.join(dest, "laya_mlx-0.1.0-py3-none-any.whl"), "w") as f:
                    f.write(\(wheelContents.debugDescription))
                sys.exit(0)
            if args and args[0] == "install":
                with open(os.path.join(here, "pip-install.marker"), "a") as f:
                    f.write("installed\\n")
                sys.exit(0)
            sys.exit(1)
            """
        try source.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    /// The owner's rule, as a test: nothing goes on the startup disk. Both the environment
    /// and the Hugging Face cache resolve inside the configured library.
    @Test func everythingLandsInsideTheModelLibrary() throws {
        let library = URL(fileURLWithPath: "/Volumes/External/Local Models")
        let environment = LayaRuntime.environmentDirectory(library: library)
        let cache = LayaRuntime.hubCacheDirectory(library: library)
        #expect(environment.path.hasPrefix(library.path))
        #expect(cache.path.hasPrefix(library.path))
        // The same `Engine Cache` directory every other Python engine here writes to,
        // rather than a second copy of the hub layout beside it.
        #expect(cache.lastPathComponent == "Engine Cache")
        #expect(LayaRuntime.pythonPath(environment: environment).path
                .hasPrefix(environment.path))

        // And the child environment points HF_HOME there, which is the line that actually
        // stops `~/.cache/huggingface` filling the boot volume.
        let child = LayaRuntime.childEnvironment(hubCache: cache)
        #expect(child["HF_HOME"] == cache.path)
        #expect(child["HF_HUB_DISABLE_TELEMETRY"] == "1")
        #expect(child["HF_TOKEN"] == nil, "no token unless one was given")
        // Same rule, pip's own cache: left unset it lands at ~/Library/Caches/pip on the
        // startup disk regardless of HF_HOME, which is exactly the thing this feature's
        // error text promises will not happen.
        let pipCache = try #require(child["PIP_CACHE_DIR"])
        #expect(pipCache.hasPrefix(library.path), "pip's cache stays inside the model library")
        #expect(!pipCache.hasPrefix(
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches").path
        ))
    }

    @Test func withNoLibraryConfiguredItRefusesRatherThanUsingTheStartupDisk() async {
        let installation = LayaRuntime.installation(library: nil, script: nil)
        #expect(installation.missing == .libraryNotConfigured)
        #expect(!installation.isInstalled)

        let runtime = LayaRuntime()
        await runtime.configure(library: { nil }, script: { nil })
        await #expect(throws: LayaInstallError.noModelLibrary) {
            try await runtime.install()
        }
    }

    /// The no-library message is what the owner reads next to the setup action. It has to
    /// say what to do, and it must not tell them internal storage is unsupported — an
    /// explicitly chosen folder on the startup disk is accepted (issue #110).
    @Test func theNoLibraryMessageAsksForAChoiceWithoutRulingOutInternalStorage() {
        let messages = [
            LayaRuntime.installation(library: nil, script: nil).detail,
            LayaInstallError.noModelLibrary.localizedDescription,
        ]
        for message in messages {
            #expect(message.localizedCaseInsensitiveContains("choose"))
            #expect(message.contains("Engine Cache"))
            #expect(!message.localizedCaseInsensitiveContains("startup disk"))
        }
    }

    /// The gate is "a folder was chosen and exists", not "the folder is on another
    /// volume": a folder in the home directory gets past it.
    @Test func anExplicitlyChosenInternalFolderPassesTheLibraryGate() throws {
        let library = FileManager.default.temporaryDirectory
            .appendingPathComponent("laya-internal-library-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: library) }

        let installation = LayaRuntime.installation(library: library, script: nil)
        #expect(installation.missing != .libraryNotConfigured)
        #expect(installation.missing != .libraryUnreachable(library.path))
    }

    /// An external drive that is not mounted is its own answer, not "not installed":
    /// the cure is to plug the drive in, not to download a gigabyte again.
    @Test func anUnmountedLibraryIsReportedAsUnreachable() async {
        let missing = URL(fileURLWithPath: "/Volumes/NotMountedRightNow/Local Models")
        let installation = LayaRuntime.installation(library: missing, script: nil)
        #expect(installation.missing == .libraryUnreachable(missing.path))

        let runtime = LayaRuntime()
        await runtime.configure(library: { missing }, script: { nil })
        await #expect(throws: LayaInstallError.libraryUnreachable(missing.path)) {
            try await runtime.install()
        }
    }

    /// A fake environment, built by hand: the checks read the filesystem rather than
    /// running the interpreter, so an install can be asserted on without one.
    @Test func itWalksTheInstallStatesInOrder() throws {
        let library = scratch()
        defer { try? FileManager.default.removeItem(at: library) }
        let manager = FileManager.default
        let script = library.appendingPathComponent("laya_sidecar.py")
        try "#".write(to: script, atomically: true, encoding: .utf8)

        // Nothing yet.
        #expect(LayaRuntime.installation(library: library, script: script).missing
                == .environment)

        // An environment with an interpreter but no package is still `.environment`: a
        // half-built venv is not an install, and reporting it as one would fail at the
        // first question instead of at the button.
        let environment = LayaRuntime.environmentDirectory(library: library)
        let bin = environment.appendingPathComponent("bin")
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        try manager.copyItem(
            at: URL(fileURLWithPath: "/usr/bin/python3"),
            to: bin.appendingPathComponent("python3")
        )
        #expect(LayaRuntime.installation(library: library, script: script).missing
                == .environment)

        // Package in place, weights not.
        let packages = environment
            .appendingPathComponent("lib/python3.13/site-packages/laya_mlx")
        try manager.createDirectory(at: packages, withIntermediateDirectories: true)
        try "".write(
            to: packages.appendingPathComponent("__init__.py"),
            atomically: true, encoding: .utf8
        )
        #expect(LayaRuntime.installation(library: library, script: script).missing
                == .checkpoint(.english))

        // And the weights, at the pinned revision. A snapshot under a *different* revision
        // does not count — that is the whole point of pinning one.
        let cache = LayaRuntime.hubCacheDirectory(library: library)
        let wrong = LayaRuntime.checkpointDirectory(.english, hubCache: cache)
            .appendingPathComponent("snapshots/0000000000000000000000000000000000000000")
        try manager.createDirectory(at: wrong, withIntermediateDirectories: true)
        try "w".write(
            to: wrong.appendingPathComponent("model.safetensors"),
            atomically: true, encoding: .utf8
        )
        #expect(LayaRuntime.installation(library: library, script: script).missing
                == .checkpoint(.english), "a different revision is not this one")

        let right = LayaRuntime.checkpointDirectory(.english, hubCache: cache)
            .appendingPathComponent("snapshots/\(LayaCheckpoint.english.revision)")
        try manager.createDirectory(at: right, withIntermediateDirectories: true)
        try "w".write(
            to: right.appendingPathComponent("model.safetensors"),
            atomically: true, encoding: .utf8
        )
        let done = LayaRuntime.installation(library: library, script: script)
        #expect(done.isInstalled)
        #expect(done.installedCheckpoints == [.english])

        // Without the driver script there is nothing to run, whatever is downloaded.
        #expect(LayaRuntime.installation(library: library, script: nil).missing
                == .environment)
    }

    /// python.org's installer with its links declined leaves the interpreter only in its
    /// framework. The list used to stop at Homebrew and /usr/local, so such a Mac was told
    /// no Python was there — the face camera's bug, in Laya's own copy of the list.
    @Test func aPythonOrgFrameworkOnlyInstallIsFound() {
        let framework = "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3.12"
        let found = LayaRuntime.locatePython(
            isExecutable: { $0 == framework || $0 == "/usr/bin/python3" },
            version: { $0.path == framework ? (3, 12) : (3, 9) }
        )
        #expect(found?.path == framework)
    }

    @Test func aTooOldInterpreterIsNotUsedToBuildTheEnvironment() {
        // macOS ships 3.9 and laya-mlx needs 3.11: the candidate list is searched newest
        // first and anything older is skipped rather than used and failed later.
        let chosen = LayaRuntime.locatePython(
            candidates: ["/usr/bin/python3", "/bin/sh"],
            version: { url in url.path == "/usr/bin/python3" ? (3, 9) : nil }
        )
        #expect(chosen == nil)
        let newer = LayaRuntime.locatePython(
            candidates: ["/usr/bin/python3"], version: { _ in (3, 13) }
        )
        #expect(newer?.path == "/usr/bin/python3")
    }

    /// The idle unload is a memory rule, and it is measured from the last *use*.
    @Test func anIdleCheckpointIsReleasedAndABusyOneIsNot() async throws {
        let runtime = LayaRuntime()
        // Nothing loaded: there is nothing to unload and it says so rather than churning.
        #expect(await runtime.unloadIfIdle() == false)
        #expect(await runtime.isLoaded == false)
        #expect(LayaRuntime.idleUnloadSeconds >= 600, "long enough to cover a work session")
    }

    /// The pins are the whole reproducibility story: there are no upstream git tags, so the
    /// wheel digest and the three commit shas are all there is to hold on to.
    @Test func thePinsAreExactRatherThanRanges() {
        #expect(LayaPackage.requirement == "laya-mlx==0.1.0")
        #expect(LayaPackage.wheelSHA256.count == 64)
        for checkpoint in LayaCheckpoint.allCases {
            #expect(checkpoint.revision.count == 40, "a full commit sha, not a branch")
            #expect(checkpoint.revision.allSatisfy { $0.isHexDigit })
            #expect(checkpoint.repository.hasSuffix("-mlx"), "the MLX port, not upstream")
            #expect(checkpoint.downloadBytes > 500_000_000)
        }
        // The library's own default is the upstream PyTorch repo, which this runtime can
        // never use — so no checkpoint here may be spelled the way that default is.
        let repositories = LayaCheckpoint.allCases.map(\.repository)
        #expect(!repositories.contains("convaiinnovations/laya"))
    }

    /// The hashing primitive the install step is built on, against a published test
    /// vector rather than a value this test invented — so a broken implementation fails
    /// here rather than only in a harder-to-read end-to-end test.
    @Test func sha256HexMatchesAPublishedTestVector() throws {
        let file = scratch().appendingPathComponent("vector.txt")
        try "abc".write(to: file, atomically: true, encoding: .utf8)
        // NIST's own SHA-256("abc") example.
        #expect(
            try LayaRuntime.sha256Hex(ofFileAt: file)
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    /// The mutation the brief describes exactly: the digest is recorded and shown in the
    /// panel, but unless the install step actually checks it, a wheel with the wrong bytes
    /// installs exactly like the right one. Drives the real `LayaRuntime.install()` through
    /// a fake `pip` that hands back a wheel that cannot match the pin, and proves the
    /// mismatch is caught — clearly, and before `pip install` ever runs — rather than
    /// discovered later with `laya_mlx` already on disk.
    ///
    /// If the comparison in `downloadAndVerifyWheel` is deleted, the install goes on to
    /// `python -m pip install`, the marker below is written, and this test fails on that
    /// assertion rather than only on the thrown error's type.
    @Test func aWrongWheelDigestFailsTheInstallBeforeAnythingIsInstalled() async throws {
        let library = scratch()
        defer { try? FileManager.default.removeItem(at: library) }
        let environment = LayaRuntime.environmentDirectory(library: library)
        let bin = environment.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // An environment of a Python the locks cover, so `install()` gets past choosing a
        // lock and reaches the wheel download this test is actually about. Its interpreter
        // only records a `pip install` — nothing here may install anything for real.
        try "home = /x\nversion = 3.13.7\n".write(
            to: environment.appendingPathComponent("pyvenv.cfg"), atomically: true, encoding: .utf8
        )
        try writeFakePython(at: bin.appendingPathComponent("python3"))
        try writeFakePip(at: bin.appendingPathComponent("pip"), wheelContents: "not the pinned wheel")

        let runtime = LayaRuntime()
        await runtime.configure(library: { library }, script: { nil })
        do {
            try await runtime.install(checkpoint: .english) { _ in }
            Issue.record("a wheel that does not match the pin was installed")
        } catch let LayaInstallError.wheelHashMismatch(expected, got) {
            #expect(expected == LayaPackage.wheelSHA256, "measured against the real pin")
            #expect(got != expected)
        } catch {
            Issue.record("expected wheelHashMismatch, got \(error)")
        }
        #expect(
            !FileManager.default.fileExists(
                atPath: bin.appendingPathComponent("pip-install.marker").path
            ),
            "pip install must never run on a wheel that failed verification"
        )
        #expect(
            !LayaRuntime.hasPackage(environment: environment),
            "nothing half-installed: the venv exists, laya_mlx does not"
        )
    }
}

// MARK: - The real driver script, over a stand-in library

/// `laya_sidecar.py` itself — the script the app ships, not `FakeSidecar` — over a stand-in
/// `laya_mlx` that loads nothing: a tokenizer that counts words, a 96-token context with 48 of
/// question, and a `system_one` that writes down every state it is handed. Its `common`
/// module builds a question the way laya-mlx 0.1.0's does — each option held to 48 tokens,
/// the whole question to `head_max_len`, the question's own text cut first — which is enough
/// to prove what the script does *before* the library sees a request; nothing here needs MLX,
/// weights or a network.
///
/// "Is this true?" with no criteria is "noul question: Is this true?" (5 words) and the two
/// default options (8 and 6 with their mask tokens), so it leaves 96 − 22 − 1 = 73 tokens of
/// room for the state.
struct StubLayaLibrary {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("laya-stub-\(UUID().uuidString)", isDirectory: true)
        let package = directory.appendingPathComponent("laya_mlx", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try """
        import json, os
        __version__ = "stub"
        _HERE = os.path.dirname(os.path.abspath(__file__))

        class _Tokenizer:
            mask_token = "[MASK]"
            cls_token_id, sep_token_id, mask_token_id = 1, 2, 3
            def __call__(self, text, add_special_tokens=False):
                return {"input_ids": [4] * len(text.split())}

        class _Agent:
            cfg = {"max_len": 96, "head_max_len": 48}
            tok = _Tokenizer()
            @staticmethod
            def _to_internal(q):
                ins = q["instructions"]
                crit = q.get("criteria")
                if q["type"] == "choice" and isinstance(crit, list):
                    crit = dict.fromkeys(crit)
                return {"t": q["type"], "ins": ins if isinstance(ins, str) else json.dumps(ins),
                        "crit": crit}
            def system_one(self, state, questions):
                with open(os.path.join(_HERE, "asked.jsonl"), "a") as f:
                    f.write(json.dumps(list(state) if isinstance(state, dict) else state) + "\\n")
                return {"answers": {n: {"type": "noul", "noul": 0.5, "confidence": 0.9}
                                    for n in questions}}

        def load(model_id, **kwargs):
            return _Agent()
        """.write(to: package.appendingPathComponent("__init__.py"), atomically: true, encoding: .utf8)
        try """
        import json

        def serialize_state(state):
            return state if isinstance(state, str) else json.dumps(state)

        def _text(value):
            return value if isinstance(value, str) else json.dumps(value)

        def render_options(q):
            crit = q.get("crit")
            if q["t"] == "choice":
                return [k if v in (None, "") else k + ": " + _text(v) for k, v in crit.items()]
            if q["t"] == "score":
                return ["level %d: %s" % (i, _text(c)) for i, c in enumerate(crit)]
            crit = crit or {}
            no, yes = crit.get("false"), crit.get("true")
            return ["false: " + (_text(no) if no not in (None, "") else "no, the statement does not hold"),
                    "true: " + (_text(yes) if yes not in (None, "") else "yes, the statement holds")]

        def build_prefix(tok, q, head_max_len=192, option_order=None):
            head = tok("%s question: %s" % (q["t"], q["ins"]))["input_ids"]
            options = [[tok.mask_token_id] + tok(" " + o)["input_ids"][:48] for o in render_options(q)]
            budget = head_max_len - sum(len(o) for o in options)
            if budget < 16:
                each = max(4, (head_max_len - 16) // max(1, len(options)))
                options = [o[:each] for o in options]
                budget = head_max_len - sum(len(o) for o in options)
            ids = [tok.cls_token_id] + head[:max(8, budget)] + [tok.sep_token_id]
            markers = []
            for o in options:
                markers.append(len(ids))
                ids.extend(o)
            ids.append(tok.sep_token_id)
            return ids, markers
        """.write(to: package.appendingPathComponent("common.py"), atomically: true, encoding: .utf8)
    }

    func clean() { try? FileManager.default.removeItem(at: directory) }

    /// Every state `system_one` was handed, one JSON value per line: the key list for an
    /// object, in the order it arrived.
    var asked: [String] {
        let log = directory.appendingPathComponent("laya_mlx/asked.jsonl")
        return ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    var configuration: LayaSidecar.Configuration {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/laya/laya_sidecar.py")
        return .init(
            python: URL(fileURLWithPath: "/usr/bin/python3"), script: script,
            checkpoint: .english, environment: ["PYTHONPATH": directory.path],
            requestTimeout: 10, startTimeout: 30
        )
    }
}

@Suite("The Laya driver script")
struct LayaDriverScriptTests {

    private var question: [String: Any] { ["q": ["type": "noul", "instructions": "Is this true?"]] }

    /// laya-mlx cuts a state to fit its context and answers about what is left, with the
    /// same confidence as ever. A routing state — the message and every candidate model —
    /// runs to a thousand tokens and more against the English checkpoint's 512, and which
    /// part fell off the end was the part serialised last. The script now measures first
    /// and refuses, and the router goes on to a lane that can read the whole thing.
    @Test func aStateLongerThanTheCheckpointReadsIsRefusedNotTruncated() async throws {
        let library = try StubLayaLibrary()
        defer { library.clean() }
        let sidecar = LayaSidecar(
            configuration: library.configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()

        let long = Array(repeating: "word", count: 100).joined(separator: " ")
        await #expect(throws: DecisionLaneError.stateTooLong(
            tokens: 100, limit: 73, checkpoint: LayaCheckpoint.english.displayName
        )) {
            _ = try await sidecar.decide(state: long, questions: question)
        }
        #expect(library.asked.isEmpty, "the library was handed a state it would have cut")

        // A refusal about one request, not a fault: the process stays, and the next state
        // that fits is answered.
        #expect(await sidecar.isRunning)
        let fits = Array(repeating: "word", count: 73).joined(separator: " ")
        let answered = try await sidecar.decide(state: fits, questions: question)
        #expect(answered.answers["q"]?.noul == 0.5)
        #expect(library.asked.count == 1)
        await sidecar.stop()
    }

    /// The question gets the same silent treatment one step earlier: laya-mlx holds each
    /// option to 48 tokens and the whole question to its head budget, and answers about what
    /// is left. The script measures the question first and refuses one the library would cut.
    @Test func aQuestionTheLibraryWouldCutIsRefused() async throws {
        let library = try StubLayaLibrary()
        defer { library.clean() }
        let sidecar = LayaSidecar(
            configuration: library.configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()

        let long = Array(repeating: "word", count: 60).joined(separator: " ")
        // "noul question: Is this true?" is 5; the default false option 8; the true one 62.
        await #expect(throws: DecisionLaneError.questionTooLong(
            question: "q", tokens: 75, limit: 48, checkpoint: LayaCheckpoint.english.displayName
        )) {
            _ = try await sidecar.decide(state: "a state", questions: [
                "q": ["type": "noul", "instructions": "Is this true?", "criteria": ["true": long]],
            ])
        }
        #expect(library.asked.isEmpty, "the library was handed a question it would have cut")

        #expect(await sidecar.isRunning)
        _ = try await sidecar.decide(state: "a state", questions: question)
        #expect(library.asked.count == 1)
        await sidecar.stop()
    }

    /// The same state must be the same input every time. Its keys used to go out in the
    /// launch's dictionary order, so one state read differently from one launch to the
    /// next — and what a long one lost was chance.
    @Test func aStateGoesOutWithItsKeysInOneOrder() async throws {
        let library = try StubLayaLibrary()
        defer { library.clean() }
        let sidecar = LayaSidecar(
            configuration: library.configuration, registry: ChildProcessRegistry()
        )
        try await sidecar.start()
        let keys = ["zeta", "eta", "alpha", "delta", "mu", "beta", "kappa", "gamma"]
        let state = JSONContent.object(Dictionary(
            uniqueKeysWithValues: keys.map { ($0, JSONContent.string("x")) }
        ))

        _ = try await sidecar.decide(state: LayaWire.state(state), questions: question)

        let received = try JSONDecoder().decode(
            [String].self, from: Data(try #require(library.asked.first).utf8)
        )
        #expect(received == keys.sorted())
        await sidecar.stop()
    }
}

// MARK: - One long state, through the router

/// `stateTooLong` is a refusal of one request by a lane that is perfectly well. The router's
/// catch-all marked any lane that threw as not ready for the readiness window, so one ability's
/// long state took Laya away from every other ability's short ones for two seconds.
@Suite("A state Laya refuses, through the router", .serialized)
struct LayaRefusalRoutingTests {

    /// A fake sidecar that refuses any state containing LONG, the way the real one does a
    /// state longer than its checkpoint reads.
    private static func refusingRuntime(_ fake: FakeSidecar) async throws -> LayaRuntime {
        let hook = "    if \"LONG\" in json.dumps(request.get(\"state\")):\n"
            + "        print(json.dumps({\"id\": request.get(\"id\"), \"ok\": False, "
            + "\"kind\": \"state_too_long\", \"error\": \"too long\", \"tokens\": 900, "
            + "\"room\": 470}), flush=True)\n"
            + "        continue\n"
            + "    if behaviour == \"hang\":"
        let source = FakeSidecar.source("ok")
        try #require(source.contains("    if behaviour == \"hang\":"))
        try source.replacingOccurrences(of: "    if behaviour == \"hang\":", with: hook)
            .write(to: fake.script, atomically: true, encoding: .utf8)
        return try await LayaStoppedReadingRoutingTests.installedRuntime(for: fake)
    }

    @Test func aRefusedLongStateLeavesLayaReadyForTheNextShortOne() async throws {
        let fake = try FakeSidecar()
        defer { fake.clean() }
        let runtime = try await Self.refusingRuntime(fake)
        let harness = JevHarness()
        defer { harness.clean() }
        await harness.configure(key: nil)   // Jev off and keyless: no paid lane exists
        let router = DecisionRouter(service: harness.service)
        await router.register(LayaLane(runtime: runtime, checkpoint: { .english }))
        let questions = ControlAPI.DecideRequest.fixture().questions

        await #expect(throws: DecisionLaneError.stateTooLong(
            tokens: 900, limit: 470, checkpoint: LayaCheckpoint.english.displayName
        )) {
            _ = try await router.decide(.routing, state: .string("LONG routing state"), questions: questions)
        }
        let short = try await router.decide(.calibration, state: .string("short"), questions: questions)
        #expect(short.provider == DecisionLaneID.laya.wireName)
        await runtime.unload()
    }

    /// And the refusal still falls through: the long state goes to the next free lane.
    @Test func aRefusedLongStateIsAnsweredByTheNextLane() async throws {
        let fake = try FakeSidecar()
        defer { fake.clean() }
        let runtime = try await Self.refusingRuntime(fake)
        let harness = JevHarness()
        defer { harness.clean() }
        await harness.configure(key: nil)
        let router = DecisionRouter(service: harness.service)
        await router.register(LayaLane(runtime: runtime, checkpoint: { .english }))
        let oneToken = CountingLane(.oneToken)
        await router.register(oneToken)
        let questions = ControlAPI.DecideRequest.fixture().questions

        let long = try await router.decide(.routing, state: .string("LONG routing state"), questions: questions)
        #expect(long.provider == DecisionLaneID.oneToken.wireName)
        let short = try await router.decide(.calibration, state: .string("short"), questions: questions)
        #expect(short.provider == DecisionLaneID.laya.wireName)
        #expect(await oneToken.count() == 1)
        await runtime.unload()
    }
}
