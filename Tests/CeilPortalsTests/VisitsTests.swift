// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import XCTest

/// Tests of the frames that a visitor does not accept on a visit: those that are not from its connection (rule 5), and
/// those that do not come from its host (rule 19). The host is a peer played by the test (see `Peer`).
@MainActor final class VisitsTests: XCTestCase {
  /// The visitor has two entries, `@enter` and `read`, so a `sync` of 1 or 2 is valid. Each frame also carries the
  /// reply to `read`, which is accepted only if the `sync` is valid. Before the host has replied to `@enter`, only 1
  /// is valid.
  func testAVisitEndsWithGoneWhenTheSyncOfAFrameIsNotTheIndexOfOneOfItsEntries() async throws {
    for (sync, isValid) in [(0, false), (1, true), (2, true), (3, false)] {
      let core = PortalsCore(), host = Peer(on: PeerMedium())
      var closes: [String] = []
      let sensor = try await host.accept(
        Task { try await core.open("sensor", over: host, onClose: { closes.append("\($0)") }) })
      let reading = Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } }
      await until { host.sent.count == 3 }
      host.pass(try XCTUnwrap(host.nextFrame([["reply": 2, "payload": 21]], sync: sync)))
      let read = await reading.value
      XCTAssertEqual(read, isValid ? "21" : "gone", "sync \(sync)")
      XCTAssertEqual(closes, isValid ? [] : ["gone"], "sync \(sync)")
      XCTAssertEqual(sensor.endReason.map { "\($0)" }, isValid ? nil : "gone", "sync \(sync)")
      XCTAssertEqual(host.sent.count, 4, "sync \(sync)")  // the acknowledgement, or the ended frame
      XCTAssertEqual(host.newest?["error"] as? [String: String], isValid ? nil : ["code": "gone"], "sync \(sync)")
      sensor.close()
    }
    for (sync, entered) in [(0, "gone"), (1, #""sensor""#), (2, "gone")] {
      let core = PortalsCore(), host = Peer(on: PeerMedium())
      let entering = Task { await outcome { try await core.open("sensor", over: host).name } }
      await until { host.newest != nil }
      host.pass(try XCTUnwrap(host.nextFrame([["reply": 1]], sync: sync)))
      let name = await entering.value
      XCTAssertEqual(name, entered, "sync \(sync)")
      core.detach(host)
    }
  }

  /// The library shows the application of a visit no sender. It numbers the senders for the core, and `senders` holds
  /// what each number identifies: the host's ether and `who`, for as long as the visit lasts, also while the ether
  /// reports another `who`.
  func testTheSenderOfAVisitIsItsHostForAsLongAsTheVisitLasts() async throws {
    let core = PortalsCore(), host = Peer(who: "the host", on: PeerMedium())
    let sensor = try await host.accept(Task { try await core.open("sensor", over: host) })
    let number = try XCTUnwrap(core.senders.first { $0.value.who == "the host" }?.key)
    XCTAssertTrue(core.senders[number]?.ether === host)
    let reading = Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } }
    await until { host.sent.count == 3 }
    let reply = try XCTUnwrap(host.nextFrame([["reply": 2, "payload": 21]]))
    for who in ["alice", "bob"] {
      host.who = who
      await host.deliver(reply)
    }
    XCTAssertEqual(core.senders.values.map(\.who).sorted(), ["bob", "the host"])
    XCTAssertEqual(core.senders[number]?.who, "the host")
    host.who = "the host"
    host.pass(reply)
    let read = await reading.value
    XCTAssertEqual(read, "21")
    sensor.close()
    XCTAssertEqual(core.senders.count, 0)
  }

  /// Every frame has the ids of the visit. It arrives over another ether that reports the same `who`, and over the
  /// host's ether while that reports another one. Then two of the same frames arrive from the host.
  func testAFrameFromAnotherSenderChangesNothingOnAVisitAndGetsNoFrameInReturn() async throws {
    let core = PortalsCore(), medium = PeerMedium(), host = Peer(who: "the host", on: PeerMedium())
    let stranger = Peer(who: "the host", on: medium)
    var rings = 0, closes: [String] = []
    let ring: VisitorAction = { _ in
      rings += 1
      return nil
    }
    try core.expose("lamp", over: medium, allow: .everyone)
    let sensor = try await host.accept(
      Task { try await core.open("sensor", over: host, actions: ["ring": ring], onClose: { closes.append("\($0)") }) })
    let reading = Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } }
    await until { host.sent.count == 3 }
    let forged = [
      host.nextFrame([["reply": 2, "payload": "forged"], ["call": "ring"]]),  // settles the call, and runs the action
      host.nextFrame(sync: 9), host.leaveFrame(),  // each ends the visit
    ].compactMap { $0 }
    XCTAssertEqual(forged.count, 3)
    await host.deliver(try XCTUnwrap(host.nextFrame()))  // acknowledges the call, so that it is not resent meanwhile
    for frame in forged {
      await stranger.deliver(frame)
      host.who = "alice"
      await host.deliver(frame)
      host.who = "the host"
    }
    XCTAssertEqual([stranger.sent.count, host.sent.count], [0, 3], "a frame is sent in return")
    XCTAssertEqual(rings, 0)
    XCTAssertEqual(closes, [])
    XCTAssertNil(sensor.endReason)
    await host.deliver(forged[0])
    let read = await reading.value
    XCTAssertEqual(read, #""forged""#)
    XCTAssertEqual(rings, 1)
    await host.deliver(forged[2])
    XCTAssertEqual(closes, ["gone: left"])
    core.unexpose("lamp")
  }
}
