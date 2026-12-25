// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import XCTest

/// Tests of the replies that arrive for the calls of this side. A reply that refers to no pending call is ignored
/// (rule 17). The other side is a peer played by the test (see `Peer`).
@MainActor final class RepliesTests: XCTestCase {
  func testAVisitorIgnoresEveryReplyThatRefersToNoPendingCall() async throws {
    let core = PortalsCore(), host = Peer(on: PeerMedium())
    let sensor = try await host.accept(Task { try await core.open("sensor", over: host) })
    try await checkReplies(from: host) { try await sensor.call($0, timeout: $1) }
    XCTAssertNil(sensor.endReason)
    sensor.close()
  }

  func testAHostIgnoresEveryReplyThatRefersToNoPendingCall() async throws {
    let core = PortalsCore(), medium = PeerMedium(), peer = Peer(on: medium)
    var entered: Visitor?
    try core.expose("sensor", over: medium, allow: .everyone, onOpen: { entered = $0 })
    await peer.deliver(peer.enterFrame("sensor", id: "a1"))
    await peer.deliver(try XCTUnwrap(peer.nextFrame()))
    let visitor = try XCTUnwrap(entered)
    try await checkReplies(from: peer) { try await visitor.call($0, timeout: $1) }
    XCTAssertNil(visitor.endReason)
    core.unexpose("sensor")
  }

  /// Makes two calls, and lets the peer send these replies, each in one frame: to the entry before the two calls, which
  /// has its reply or is no call, to a call that this side makes only later, to the first call, to the first call
  /// again, and to the second call. Then makes that later call, and one that stops waiting before its reply arrives.
  private func checkReplies(
    from peer: Peer, call: @escaping @MainActor (String, Duration) async throws -> Any?
  ) async throws {
    /// Starts a call, and returns its index once it has arrived at the peer. The result of a call that gets no reply is
    /// `timeout`.
    func start(
      _ action: String, timeout: Duration = .seconds(5)
    ) async throws -> (index: Int, result: Task<String, Never>) {
      let result = Task { await outcome { try await call(action, timeout) } }
      let sent = { (peer.newest?["queue"] as? [[String: Any]])?.last { $0["call"] as? String == action } }
      await until { sent() != nil }
      return (try XCTUnwrap(sent()?["index"] as? Int), result)
    }
    func reply(to index: Int, _ payload: String) async throws {
      await peer.deliver(try XCTUnwrap(peer.nextFrame([["reply": index, "payload": payload]])))
    }
    let first = try await start("first"), second = try await start("second")
    try await reply(to: first.index - 1, "not to a pending call")
    try await reply(to: second.index + 1, "too early")
    try await reply(to: first.index, "to the first")
    try await reply(to: first.index, "to the first again")
    try await reply(to: second.index, "to the second")
    let third = try await start("third")
    XCTAssertEqual(third.index, second.index + 1)
    try await reply(to: third.index, "to the third")
    let late = try await start("late", timeout: .milliseconds(20)), lateResult = await late.result.value
    try await reply(to: late.index, "too late")
    let last = try await start("last")
    try await reply(to: last.index, "to the last")
    let results = await [first.result.value, second.result.value, third.result.value, lateResult, last.result.value]
    XCTAssertEqual(
      results, [#""to the first""#, #""to the second""#, #""to the third""#, "timeout", #""to the last""#])
  }
}
