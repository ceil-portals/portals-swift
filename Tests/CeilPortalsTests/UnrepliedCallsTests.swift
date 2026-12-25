// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import XCTest

/// Tests of the calls of the other side that have no reply yet: the order of the replies that wait for space, and the
/// limit of 256 such calls on one connection. The other side is a peer played by the test (see `Peer`).
@MainActor final class UnrepliedCallsTests: XCTestCase {
  /// The queue of a connection has space for one reply of 10,000 bytes at a time. A later reply that would fit waits
  /// behind an earlier one that does not, because a reply to an action that ended later has a larger index (rule 16).
  func testRepliesAreSentInTheOrderTheyWereMadeAlsoWhenOnlyALaterOneFits() async throws {
    let host = try Host(), visitor = try await host.enter()
    defer { host.finish() }
    await visitor.deliver(
      try XCTUnwrap(visitor.nextFrame([10_000, 10_000, 10].map { ["call": "read", "payload": $0] })))
    await until { host.runs == 3 }
    await until { visitor.replies.map(\.call) == [2] }
    XCTAssertEqual(visitor.replies.map(\.call), [2])
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame()))  // acknowledges the first reply, which frees its space
    XCTAssertEqual(visitor.replies.map(\.call), [3, 4])
  }

  func testACallAfter256CallsWhoseActionsRunGetsFailedAndDoesNotRunUntilTheyHaveReplies() async throws {
    let host = try Host(), visitor = try await host.enter()
    defer { host.finish() }
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame(Array(repeating: ["call": "wait"], count: 257))))
    await until { host.runs == 256 }
    XCTAssertEqual(visitor.replies.map(\.call), [258])
    XCTAssertEqual(visitor.replies.map(\.code), ["failed"])
    XCTAssertEqual(visitor.replies.map(\.message), [limitMessage])
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame([["call": "wait"]])))
    XCTAssertEqual(visitor.replies.map(\.call), [259])
    XCTAssertEqual(visitor.replies.map(\.code), ["failed"])
    // One action ends, and one more call runs.
    host.waiting.removeFirst().resume()
    await until { visitor.replies.map(\.call) == [259, 2] }
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame([["call": "wait"]])))
    await until { host.runs == 257 }
    XCTAssertEqual(host.runs, 257)
    XCTAssertEqual(host.closes, [])
  }

  /// 256 results of 1,000 bytes: 16 of them fill the queue, and 240 replies wait.
  func testRepliesThatWaitForSpaceCountTowardsTheLimit() async throws {
    let host = try Host(), visitor = try await host.enter()
    defer { host.finish() }
    await visitor.deliver(
      try XCTUnwrap(visitor.nextFrame(Array(repeating: ["call": "read", "payload": 1_000], count: 256))))
    await until { host.runs == 256 }
    await until { visitor.replies.count == 16 }
    XCTAssertEqual(visitor.replies.count, 16)
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame(Array(repeating: ["call": "wait"], count: 17))))
    await until { host.runs == 256 + 16 }
    let refused = visitor.replies.first
    XCTAssertEqual(refused?.call, 274)  // the last of the 17 calls
    XCTAssertEqual(refused?.code, "failed")
    XCTAssertEqual(host.runs, 256 + 16)
  }

  /// A visitor accepts every call of its host immediately, so a host that acknowledges nothing can fill the queue with
  /// replies. The connection then ends, because a call must have a reply.
  func testAVisitEndsWithGoneWhenACallAfterTheLimitCannotGetItsReply() async throws {
    let core = PortalsCore(), host = Peer(on: PeerMedium())
    var runs = 0, waiting: [CheckedContinuation<Void, Never>] = [], closes: [String] = []
    defer { waiting.forEach { $0.resume() } }
    let wait: VisitorAction = { _ in
      runs += 1
      await withCheckedContinuation { waiting.append($0) }
      return nil
    }
    let sensor = try await host.accept(
      Task {
        try await core.open("sensor", over: host, actions: ["wait": wait], onClose: { closes.append("\($0)") })
      })
    await host.deliver(try XCTUnwrap(host.nextFrame(Array(repeating: ["call": "wait"], count: 300))))
    XCTAssertEqual(host.replies.map(\.call), Array(258 ... 301))  // the host's index 1 is its reply to `@enter`
    XCTAssertEqual(Set(host.replies.map(\.code)), ["failed"])
    XCTAssertEqual(Set(host.replies.map(\.message)), [limitMessage])
    XCTAssertNil(sensor.endReason)
    let calls = Array(repeating: ["call": "wait"], count: 3_000)
    await host.deliver(try XCTUnwrap(host.nextFrame(calls, acknowledging: false)))
    XCTAssertEqual(host.newest?["error"] as? [String: String], ["code": "gone", "message": limitMessage])
    XCTAssertEqual(closes, ["gone: \(limitMessage)"])
    XCTAssertEqual(sensor.endReason.map { "\($0)" }, "gone: \(limitMessage)")
    XCTAssertFalse(host.isAttached)
    await until { runs == 256 }
    XCTAssertEqual(runs, 256)
  }
}

private let limitMessage = "limit reached: a connection can have at most 256 calls without a reply"

/// A core that exposes `sensor`. Its action `read` returns as many characters as its payload states, and its action
/// `wait` returns when the test resumes it.
@MainActor private final class Host {
  let core = PortalsCore(), medium = PeerMedium()
  private(set) var runs = 0, closes: [String] = []
  var waiting: [CheckedContinuation<Void, Never>] = []

  init() throws {
    try core.expose(
      "sensor", over: medium, allow: .everyone,
      actions: [
        "read": { [self] payload, _ in
          runs += 1
          return String(repeating: "x", count: payload as? Int ?? 0)
        },
        "wait": { [self] _, _ in
          runs += 1
          await withCheckedContinuation { waiting.append($0) }
          return nil
        },
      ],
      onClose: { [self] _, reason in closes.append("\(reason)") })
  }

  /// Returns a visitor whose connection has opened.
  func enter() async throws -> Peer {
    let visitor = Peer(on: medium)
    await visitor.deliver(visitor.enterFrame("sensor", id: "a1"))
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame()))
    return visitor
  }

  /// Unexposes the name, which releases the actions, and lets every action return that still waits.
  func finish() {
    core.unexpose("sensor")
    waiting.forEach { $0.resume() }
  }
}

extension Peer {
  /// The replies in the core's newest frame: the index of the call, and the code and the message of its error.
  fileprivate var replies: [(call: Int, code: String?, message: String?)] {
    (newest?["queue"] as? [[String: Any]] ?? []).compactMap { entry in
      let error = entry["error"] as? [String: Any]
      return (entry["reply"] as? Int).map { ($0, error?["code"] as? String, error?["message"] as? String) }
    }
  }
}
