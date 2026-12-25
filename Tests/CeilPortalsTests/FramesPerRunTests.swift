// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import Foundation
import XCTest

/// Tests of when a core sends: what it queues for a connection in one run of the main actor is sent in one frame, at
/// the end of that run, and resent once per resend interval. The other side is a peer played by the test (see `Peer`),
/// so the frames are counted at the ether.
@MainActor final class FramesPerRunTests: XCTestCase {
  func testFiveCallsStartedTogetherAreSentInOneFrame() async throws {
    let (sensor, host) = try await enter("sensor", of: PortalsCore()), sent = host.sent.count
    let calls = (1 ... 5).map { _ in Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } } }
    await until { host.sent.count > sent }
    XCTAssertEqual(host.frames(after: sent), ["2 read, 3 read, 4 read, 5 read, 6 read"])
    sensor.close()
    for call in calls { _ = await call.value }
  }

  /// Five actions wait, and are resumed together. Five others end without waiting, so their replies are in the frame
  /// that acknowledges their calls.
  func testFiveActionsThatEndInTheSameRunHaveTheirRepliesInOneFrame() async throws {
    let host = try Host(), visitor = try await host.enter()
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame(Array(repeating: ["call": "wait"], count: 5))))
    await until { host.waiting.count == 5 }
    let sent = visitor.sent.count
    host.resume()
    await until { host.ended == 5 }
    await Task.yield()  // the core sends at the end of the run, and not at its next tick
    // The replies are in the order in which the actions ended, which is not fixed.
    let replies = visitor.frames(after: sent).map { $0.components(separatedBy: ", ").sorted() }
    XCTAssertEqual(replies, [["reply to 2", "reply to 3", "reply to 4", "reply to 5", "reply to 6"]])
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame(Array(repeating: ["call": "read"], count: 5))))
    XCTAssertEqual(
      visitor.frames(after: sent + 1), ["reply to 7, reply to 8, reply to 9, reply to 10, reply to 11"])
    host.core.unexpose("sensor")
  }

  /// The second frame acknowledges the result of the first call, and carries the second call. The acknowledgement of
  /// the second result, which no call follows, is sent once the caller has continued.
  func testACallMadeAfterTheResultOfAnotherIsSentInASecondFrame() async throws {
    let (sensor, host) = try await enter("sensor", of: PortalsCore()), sent = host.sent.count
    let calls = Task {
      await [
        outcome { try await sensor.call("first", timeout: .seconds(5)) },
        outcome { try await sensor.call("second", timeout: .seconds(5)) },
      ]
    }
    await until { host.sent.count > sent }
    host.pass(try XCTUnwrap(host.nextFrame([["reply": 2, "payload": 21]])))
    await until { host.sent.count > sent + 1 }
    XCTAssertEqual(host.frames(after: sent), ["2 first", "3 second"])
    XCTAssertEqual(host.newest?["sync"] as? Int, 2)  // the host's entries are its replies to `@enter` and to `first`
    host.pass(try XCTUnwrap(host.nextFrame([["reply": 3, "payload": 22]])))
    let results = await calls.value
    XCTAssertEqual(results, ["21", "22"])
    XCTAssertEqual(host.frames(after: sent + 2), [""])
    sensor.close()
  }

  /// Nothing but the call itself keeps the main actor busy while its caller waits.
  func testTheResultArrivesWhenTheCallerSuspendsImmediatelyAndFromDetachedTasks() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    try home.expose("sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 21 }])
    let sensor = try await away.open("sensor", over: medium.ether())
    let calling = Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } }
    try await Task.sleep(for: .milliseconds(100))
    let onTheMainActor = Task.detached { @MainActor in
      await outcome {
        let core = PortalsCore(), other = try await core.open("sensor", over: medium.ether(), timeout: .seconds(5))
        defer { other.close() }
        return try await other.call("read", timeout: .seconds(5))
      }
    }
    let elsewhere = Task.detached { try await sensor.call("read", timeout: .seconds(5)) as? Int }
    let results = await [calling.value, onTheMainActor.value]
    let fromElsewhere = try await elsewhere.value
    XCTAssertEqual(results, ["21", "21"])
    XCTAssertEqual(fromElsewhere, 21)
    sensor.close()
    home.unexpose("sensor")
  }

  /// In each case, an entry is queued and the connection ends in the same run. A detached ether gets no ended frame.
  func testWhatIsQueuedBeforeAConnectionEndsIsSentBeforeTheEndedFrame() async throws {
    let visits: [(frames: [String], end: (PortalsCore, HostSide, Peer) -> Void)] = [
      (["2 read", "ended: gone, left"], { _, sensor, _ in sensor.close() }),
      (["2 read", "ended: failed"], { _, _, host in host.nextFrame([["call": ""]]).map(host.pass) }),
      (["2 read"], { core, _, host in core.detach(host) }),
    ]
    for visit in visits {
      let core = PortalsCore(), (sensor, host) = try await enter("sensor", of: core), sent = host.sent.count
      let call = Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } }
      Task { visit.end(core, sensor, host) }
      _ = await call.value
      XCTAssertEqual(host.frames(after: sent), visit.frames)
    }
    let ends: [(frames: [String], end: (Host) -> Void)] = [
      (["reply to 2", "ended: gone, left"], { $0.visitors.last?.close() }),
      (["reply to 2", "ended: gone, closed"], { $0.core.unexpose("sensor") }),
    ]
    for end in ends {
      let host = try Host(), visitor = try await host.enter()
      await visitor.deliver(try XCTUnwrap(visitor.nextFrame([["call": "wait"]])))
      await until { host.waiting.count == 1 }
      let sent = visitor.sent.count
      host.resume()
      Task { end.end(host) }
      await until { visitor.sent.count >= sent + 2 }
      XCTAssertEqual(visitor.frames(after: sent), end.frames)
      host.core.unexpose("sensor")
    }
  }

  /// The host replies to `@enter` with an error. The visitor passes that error on in its ended frame (rule 4), and does
  /// not send `@enter` again before it.
  func testARejectedVisitorSendsNothingButTheEndedFrame() async throws {
    let core = PortalsCore(), host = Peer(on: PeerMedium())
    let entering = Task { await outcome { try await core.open("sensor", over: host).name } }
    await until { host.newest != nil }
    let rejection: [String: Any] = ["reply": 1, "error": ["code": "denied", "message": "not you"]]
    host.pass(try XCTUnwrap(host.nextFrame([rejection])))
    let entered = await entering.value
    XCTAssertEqual(entered, "denied: not you")
    XCTAssertEqual(host.frames(after: 0), ["1 @enter", "ended: denied, not you"])
  }

  func testClosingOneConnectionDoesNotDivideTheFrameOfAnother() async throws {
    let core = PortalsCore(), (sensor, host) = try await enter("sensor", of: core)
    let (lamp, _) = try await enter("lamp", of: core), sent = host.sent.count
    let first = Task { await outcome { try await sensor.call("first", timeout: .seconds(5)) } }
    Task { lamp.close() }
    let second = Task { await outcome { try await sensor.call("second", timeout: .seconds(5)) } }
    await until { host.sent.count > sent }
    XCTAssertEqual(host.frames(after: sent), ["2 first, 3 second"])
    sensor.close()
    _ = await (first.value, second.value)
  }

  /// The main thread is blocked until the core's one-second tick is due. The tick, which resends the first call, and
  /// the second call are then in one run.
  func testAResentCallAndANewOneInTheSameRunAreSentInOneFrame() async throws {
    let (sensor, host) = try await enter("sensor", of: PortalsCore()), sent = host.sent.count
    let first = Task { await outcome { try await sensor.call("first", timeout: .seconds(5)) } }
    await until { host.sent.count > sent }
    usleep(1_300_000)
    let second = Task { await outcome { try await sensor.call("second", timeout: .seconds(5)) } }
    await until { host.sent.count > sent + 1 }
    XCTAssertEqual(host.frames(after: sent), ["2 first", "2 first, 3 second"])
    sensor.close()
    _ = await (first.value, second.value)
  }

  /// A reply is queued while the visitor has no request open. The visitor's next frames have a new call, its last call
  /// again, and no entry, and each arrives twice, as when the first response is lost. Over an ether that can only
  /// respond, the reply is in each response. Over any other ether, the reply was sent, and no frame gets one in return.
  func testAnEtherThatCanOnlyRespondHasTheRepliesThatWaitInEachResponse() async throws {
    for onlyResponds in [true, false] {
      let host = try Host(), visitor = try await host.enter(onlyResponds: onlyResponds)
      let call = try XCTUnwrap(visitor.nextFrame([["call": "wait"]]))
      await visitor.deliver(call)
      await until { host.waiting.count == 1 }
      var sent = visitor.sent.count
      host.waiting.first?.resume()
      await until { host.ended == 1 }
      await Task.yield()
      XCTAssertEqual(visitor.frames(after: sent), onlyResponds ? [] : ["reply to 2"])
      let newCall = try XCTUnwrap(visitor.nextFrame([["call": "read"]], acknowledging: false))
      let noEntry = try XCTUnwrap(visitor.nextFrame(acknowledging: false))
      for next in [newCall, newCall, call, call, noEntry, noEntry] {
        sent = visitor.sent.count
        await visitor.deliver(next)
        XCTAssertEqual(visitor.frames(after: sent), onlyResponds ? ["reply to 2"] : [])
      }
      sent = visitor.sent.count
      await visitor.deliver(try XCTUnwrap(visitor.nextFrame()))
      XCTAssertEqual(visitor.frames(after: sent), [], "the visitor has acknowledged the reply")
      host.core.unexpose("sensor")
    }
    XCTAssertFalse(LocalMedium().ether().onlyResponds, "the default")
  }

  /// The host closes the visit while the visitor has no request open, so the ether drops the ended frame.
  func testTheNextFrameOfAVisitorThatMissedTheEndedFrameGetsAnotherOne() async throws {
    let host = try Host(), visitor = try await host.enter(onlyResponds: true), sent = visitor.sent.count
    let next = try XCTUnwrap(visitor.nextFrame([["call": "read"]]))
    host.visitors.last?.close()
    XCTAssertEqual(visitor.frames(after: sent), [])
    await visitor.deliver(next)
    XCTAssertEqual(visitor.frames(after: sent), ["ended: gone"])
    host.core.unexpose("sensor")
  }

  /// The first frame of each core is lost. The last core has the default interval.
  func testALostFrameIsResentAfterTheResendInterval() async throws {
    let intervals: [(PortalsCore, Duration)] = [
      (PortalsCore(resendInterval: .milliseconds(100)), .milliseconds(100)),
      (PortalsCore(resendInterval: .milliseconds(1_500)), .milliseconds(1_500)), (PortalsCore(), .seconds(1)),
    ]
    for (core, interval) in intervals {
      let host = Peer(on: PeerMedium()), start = ContinuousClock.now
      let entering = Task { await outcome { try await core.open("sensor", over: host).name } }
      await until { host.sent.count > 1 }
      let elapsed = ContinuousClock.now - start
      XCTAssertEqual(Set(host.frames(after: 0)), ["1 @enter"])
      XCTAssertGreaterThanOrEqual(elapsed, interval)
      XCTAssertLessThan(elapsed, interval + .milliseconds(800))
      core.detach(host)
      _ = await entering.value
    }
  }

  /// The ether of `alice` carries two visits, and the ether of `bob` a third one. For an empty frame on the ether of
  /// `alice`, the core sends one frame for each visit there that has an unacknowledged call.
  func testAnEmptyFrameMakesTheCoreResendWhatIsNotAcknowledgedOnItsEther() async throws {
    let host = try Host(), alice = try await host.enter("a1"), bob = try await host.enter("b1")
    await alice.deliver(alice.enterFrame("sensor", id: "a2"))
    await alice.deliver(try XCTUnwrap(alice.nextFrame()))
    /// Calls `ring` on a visit, and returns the frame that carries the call to a peer.
    func ring(_ visitor: Visitor, _ peer: Peer) async throws -> [UInt8] {
      let sent = peer.sent.count
      Task { await outcome { try await visitor.call("ring", timeout: .seconds(5)) } }
      await until { peer.sent.count > sent }
      return try XCTUnwrap(peer.sent.last)
    }
    /// Returns the frames that the core sends to `alice` for an empty frame.
    func resent() async -> [[UInt8]] {
      let sent = alice.sent.count
      await alice.deliver([])
      return Array(alice.sent.dropFirst(sent))
    }
    let idle = await resent()
    XCTAssertEqual(idle, [], "both visits are idle")
    _ = try await ring(host.visitors[1], bob)
    let sentToBob = bob.sent.count, first = try await ring(host.visitors[0], alice)
    let one = await resent()
    XCTAssertEqual(one, [first], "one visit is idle")
    let second = try await ring(host.visitors[2], alice)
    for _ in 1 ... 2 {
      let both = await resent()
      XCTAssertEqual(both, [first, second])
    }
    XCTAssertEqual(bob.sent.count, sentToBob)
    host.core.unexpose("sensor")
  }

  /// The core detaches the ether of an accepted peer after 8 ticks. An empty frame only resends the reply to `@enter`.
  func testAnEmptyFrameIsNoTick() async throws {
    let host = try Host(), visitor = Peer(on: host.medium)
    await visitor.deliver(visitor.enterFrame("sensor", id: "a1"))
    for _ in 1 ... 20 { await visitor.deliver([]) }
    XCTAssertEqual(visitor.sent.count, 21)
    XCTAssertTrue(visitor.isAttached)
    host.core.unexpose("sensor")
  }

  /// Prints how long 1,000 calls take, each made after the result of the one before.
  func testTheTimeOf1000CallsMadeOneAfterAnother() async throws {
    let medium = LocalMedium(), (near, far) = PipeEnd.pair()
    for (name, ether, exposing) in [("the local ether", medium.ether(), medium), ("two pipes", near, far)]
      as [(String, any PortalsEther, any PortalsMedium)]
    {
      let home = PortalsCore(), away = PortalsCore()
      try home.expose("sensor", over: exposing, allow: .everyone, actions: ["read": { payload, _ in payload }])
      let sensor = try await away.open("sensor", over: ether), start = ContinuousClock.now
      for number in 1 ... 1_000 {
        let read = try await sensor.call("read", number, timeout: .seconds(5)) as? Int
        guard read == number else { return XCTFail("call \(number) over \(name) returns \(read ?? -1)") }
      }
      print("timing: 1000 awaited calls over \(name): \(ContinuousClock.now - start)")
      sensor.close()
      home.unexpose("sensor")
    }
  }

  /// Enters a name that a peer exposes.
  private func enter(_ name: String, of core: PortalsCore) async throws -> (HostSide, Peer) {
    let host = Peer(on: PeerMedium())
    return (try await host.accept(Task { try await core.open(name, over: host) }), host)
  }
}

/// A core that exposes `sensor`, and resends nothing during a test. Its action `read` returns without waiting, and its
/// action `wait` when the test resumes it.
@MainActor private final class Host {
  let core = PortalsCore(resendInterval: .seconds(60)), medium = PeerMedium()
  private(set) var visitors: [Visitor] = [], waiting: [CheckedContinuation<Void, Never>] = []
  /// How many of the actions that waited have ended.
  private(set) var ended = 0

  init() throws {
    let wait: Action = { [unowned self] _, _ in
      await withCheckedContinuation { waiting.append($0) }
      ended += 1
      return nil
    }
    try core.expose(
      "sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 21 }, "wait": wait],
      onOpen: { [unowned self] in visitors.append($0) })
  }

  /// Returns a visitor whose connection has opened.
  func enter(_ id: String = "a1", onlyResponds: Bool = false) async throws -> Peer {
    let visitor = Peer(on: medium, onlyResponds: onlyResponds)
    await visitor.deliver(visitor.enterFrame("sensor", id: id))
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame()))
    return visitor
  }

  /// Lets every action that waits return. An action that is resumed has to wait for the main actor again, so the main
  /// thread is blocked until all of them do: they end in one run.
  func resume() {
    waiting.forEach { $0.resume() }
    waiting = []
    usleep(200_000)
  }
}

/// One end of two pipes, over `Pipes`: a medium for the core that exposes, and an ether for the core that enters.
@MainActor private final class PipeEnd: PortalsEther, PortalsMedium {
  private var pipes: Pipes!
  private var receive: (@MainActor ([UInt8]) -> Void)?
  private var arrived: (@MainActor (any PortalsEther, [UInt8]) -> Void)?

  private init(input: Int32, output: Int32) {
    _ = fcntl(input, F_SETFL, O_NONBLOCK)
    _ = fcntl(output, F_SETNOSIGPIPE, 1)
    pipes = Pipes(
      input: input, output: output, otherEndOpen: true,
      receive: { [weak self] frame in
        guard let self else { return }
        if let receive { receive(frame) } else { arrived?(self, frame) }
      },
      ended: { _ in })
    let pipes = pipes!
    Thread { pipes.readFrames() }.start()
  }

  static func pair() -> (PipeEnd, PipeEnd) {
    var one: [Int32] = [-1, -1], other: [Int32] = [-1, -1]
    guard pipe(&one) == 0, pipe(&other) == 0 else { fatalError("no pipes") }
    return (PipeEnd(input: one[0], output: other[1]), PipeEnd(input: other[0], output: one[1]))
  }

  deinit {
    pipes.close()
  }

  func attach(receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    self.receive = receive
  }

  func send(_ frame: [UInt8]) {
    pipes.send(frame)
  }

  func detach() {
    receive = nil
  }

  func host(
    arrived: @escaping @MainActor (any PortalsEther, [UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) {
    self.arrived = arrived
  }

  func unhost() {
    arrived = nil
  }
}

extension Peer {
  /// The frames that the core has sent after the first `count`, each as its entries: the index and the name of a call,
  /// or the index of the call that a reply is for. A frame with no entries is an empty text.
  fileprivate func frames(after count: Int) -> [String] {
    sent.dropFirst(count).map { frame in
      let text = JsonPackager.pack(frame) ?? ""
      let unpacked = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
      if let error = unpacked?["error"] as? [String: String] {
        return "ended: \([error["code"], error["message"]].compactMap { $0 }.joined(separator: ", "))"
      }
      return (unpacked?["queue"] as? [[String: Any]] ?? []).map { entry in
        entry["reply"].map { "reply to \($0)" } ?? "\(entry["index"] ?? "?") \(entry["call"] ?? "?")"
      }.joined(separator: ", ")
    }
  }
}
