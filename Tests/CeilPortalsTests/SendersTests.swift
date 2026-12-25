// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import XCTest

/// Tests of rule 19 on a host: it drops each frame of a connection that does not come from the sender that began it. A
/// sender is an ether and the `who` that it reports. The visitors are peers played by the test (see `Peer`).
/// `VisitsTests` tests the same rule on a visitor.
@MainActor final class SendersTests: XCTestCase {
  /// `bob` sends two frames of the connection of `alice` over his own ether: a call, and the ended frame. Both ethers
  /// are attached, and report an empty `who`.
  func testAFrameFromAnotherEtherWithTheSameWhoIsDroppedAndTheHostKeepsSendingToTheFirst() async throws {
    let host = try Host(), alice = try await host.enter("a1"), bob = try await host.enter("b1")
    let visitor = try XCTUnwrap(host.visitors.first), sent = [alice.sent.count, bob.sent.count]
    await bob.deliver(try XCTUnwrap(alice.nextFrame([["call": "read"]])))
    await bob.deliver(try XCTUnwrap(alice.leaveFrame()))
    await Task.yield()
    XCTAssertEqual([alice.sent.count, bob.sent.count], sent, "the host responds")
    XCTAssertEqual(host.reads, 0)
    XCTAssertNil(visitor.endReason)
    let ringing = Task { await outcome { try await visitor.call("ring", timeout: .seconds(5)) } }
    await until { alice.sent.count > sent[0] }
    XCTAssertGreaterThan(alice.sent.count, sent[0], "the host's next frame does not go to alice")
    XCTAssertEqual(bob.sent.count, sent[1], "the host's next frame goes to bob")
    let ring = try XCTUnwrap((alice.newest?["queue"] as? [[String: Any]])?.last?["index"])
    await alice.deliver(try XCTUnwrap(alice.nextFrame([["reply": ring, "payload": "rung"], ["call": "read"]])))
    let rung = await ringing.value
    await until { host.reads == 1 }
    XCTAssertEqual(rung, #""rung""#)
    XCTAssertEqual(host.reads, 1)
    XCTAssertEqual(bob.sent.count, sent[1])
  }

  func testAFrameIsDroppedWhileItsEtherReportsAnotherWho() async throws {
    for (who, other) in [("alice", "bob"), ("alice", ""), ("", "alice")] {
      try await checkThatAFrame(from: other, isDroppedAfter: who)
    }
  }

  /// The two texts are the first of a numbered list whose hashes end in the same 32 bits. The seed of `hashValue` is
  /// random in each process, so each run finds another two.
  func testTwoTextsWhoseHashesEndInTheSame32BitsAreTwoSenders() async throws {
    var texts: [UInt32: String] = [:], number = 0, pair: (String, String)?
    while pair == nil {
      number += 1
      let text = "visitor \(number)"
      pair = texts.updateValue(text, forKey: UInt32(truncatingIfNeeded: text.hashValue)).map { ($0, text) }
    }
    let (who, other) = try XCTUnwrap(pair)
    try await checkThatAFrame(from: other, isDroppedAfter: who)
  }

  /// Checks that a connection that began with `who` does not accept a frame while its ether reports `other`, and
  /// accepts the same frame when the ether reports `who` again.
  private func checkThatAFrame(from other: String, isDroppedAfter who: String) async throws {
    let host = try Host(), peer = try await host.enter("a1", who: who), sent = peer.sent.count
    let call = try XCTUnwrap(peer.nextFrame([["call": "read"]]))
    peer.who = other
    await peer.deliver(call)
    await Task.yield()
    XCTAssertEqual(peer.sent.count, sent, "the host responds to \"\(other)\" after \"\(who)\"")
    XCTAssertEqual(host.reads, 0)
    peer.who = who
    await peer.deliver(call)
    await until { host.reads == 1 }
    XCTAssertEqual(host.reads, 1)
  }

  /// The core detaches the ether of an accepted peer after 8 resend intervals without a frame. Nothing else holds the
  /// ether here, as with a medium that holds its peers' ethers weakly.
  func testAQuietPeerContinuesItsConnectionAfterItsEtherWasDetached() async throws {
    let start = ContinuousClock.now, host = try Host(resendInterval: .milliseconds(50))
    weak var ether: Peer?
    do {
      let alice = Peer(on: host.medium)
      await alice.deliver(alice.enterFrame("sensor", id: "a1"))
      ether = alice
    }
    await until { ether?.isAttached != true }
    XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(8 * 50))
    let alice = try XCTUnwrap(ether, "the core has released the ether")
    XCTAssertFalse(alice.isAttached)
    await alice.deliver(try XCTUnwrap(alice.nextFrame([["call": "read"]])))
    await until { host.reads == 1 }
    XCTAssertTrue(alice.isAttached)
    XCTAssertEqual(host.visitors.count, 1)
    XCTAssertEqual(host.reads, 1)
  }

  /// Nothing but the core holds the ether of `alice` once it is detached. If the core released it while it holds the
  /// connection, one of the ethers created next would have its address.
  func testNoEtherCreatedLaterContinuesTheConnectionOfADetachedOne() async throws {
    let host = try Host()
    var next: [UInt8] = []
    do {
      let alice = Peer(on: host.medium)
      await alice.deliver(alice.enterFrame("sensor", id: "a1"))
      next = try XCTUnwrap(alice.nextFrame())
      host.core.detach(alice)
    }
    let others = (1 ... 100).map { _ in Peer(on: host.medium) }
    for other in others { await other.deliver(next) }
    XCTAssertEqual(host.visitors.count, 0)
  }

  /// `allow` accepts one visitor at a time: it closes the visit of `alice` while the first frame of `bob` is read. Each
  /// first frame arrives twice, because a visitor resends it until the reply arrives.
  func testAVisitorContinuesItsConnectionWhenAllowHasEndedAnotherOne() async throws {
    let medium = PeerMedium(), core = PortalsCore()
    var visitor: Visitor?
    let latest = Allow { _, action in
      if action == "@enter" { visitor?.close() }
      return true
    }
    try core.expose("sensor", over: medium, allow: latest, onOpen: { visitor = $0 })
    for who in ["alice", "bob"] {
      let peer = Peer(who: who, on: medium)
      for _ in 1 ... 2 { await peer.deliver(peer.enterFrame("sensor", id: who)) }
      await peer.deliver(try XCTUnwrap(peer.nextFrame()))
      XCTAssertEqual(visitor?.who, who)
    }
    core.unexpose("sensor")
  }

  /// While the frame of `alice` that opens her connection is read, a frame of `bob` arrives. `allow` is then called for
  /// the call in the frame of `alice`.
  func testAllowIsCalledWithTheWhoOfItsFrameWhenAnotherFrameArrivesMeanwhile() async throws {
    let medium = PeerMedium(), core = PortalsCore()
    let alice = Peer(who: "alice", on: medium), bob = Peer(who: "bob", on: medium)
    var asked: [String] = []
    let allow = Allow { who, action in
      asked.append("\(who) \(action)")
      return true
    }
    try core.expose(
      "sensor", over: medium, allow: allow, onOpen: { _ in bob.pass(bob.enterFrame("sensor", id: "b1")) })
    await alice.deliver(alice.enterFrame("sensor", id: "a1"))
    await alice.deliver(try XCTUnwrap(alice.nextFrame([["call": "read"]])))
    XCTAssertEqual(asked, ["alice @enter", "bob @enter", "alice read"])
    core.unexpose("sensor")
  }

  /// The sender of a frame that arrives after its ether was detached is not known, so `allow` is not called.
  func testAFrameThatArrivesAfterItsEtherWasDetachedIsDropped() async throws {
    let medium = PeerMedium(), core = PortalsCore(), late = LateEther()
    var asked = 0
    let allow = Allow { _, _ in
      asked += 1
      return true
    }
    try core.expose("sensor", over: medium, allow: allow)
    let opening = Task { await outcome { try await core.open("lamp", over: late).name } }
    await until { late.receive != nil }
    core.detach(late)
    late.receive?(Peer(on: medium).enterFrame("sensor", id: "a1"))
    XCTAssertEqual(asked, 0)
    let opened = await opening.value
    XCTAssertEqual(opened, "gone")
    core.unexpose("sensor")
  }

  /// Each visitor is another ether with an empty `who`, and enters after the one before has left.
  func testTheNumbersOfTheSendersCountFrom1AndNoneIsUsedAgain() async throws {
    let host = try Host()
    for number: UInt32 in 1 ... 3 {
      let peer = try await host.enter("a1")
      XCTAssertEqual(Array(host.core.senders.keys), [number])
      await peer.deliver(try XCTUnwrap(peer.leaveFrame()))
      XCTAssertEqual(host.core.senders.count, 0)
    }
  }

  /// This side enters `lamp` over two ethers, so the frames that arrive on them begin no connection here. The first
  /// ether keeps its number when the connection on the other one ends, until its own connection ends too.
  func testTheFramesOfAHostThatThisSideEnteredUseOneNumber() async throws {
    let core = PortalsCore(), hosts = [Peer(on: PeerMedium()), Peer(on: PeerMedium())]
    var sides: [HostSide] = []
    for host in hosts {
      sides.append(try await host.accept(Task { try await core.open("lamp", over: host) }))
    }
    XCTAssertEqual(core.senders.keys.sorted(), [1, 2])
    sides[1].close()
    await hosts[0].deliver(try XCTUnwrap(hosts[0].nextFrame()))
    XCTAssertEqual(core.senders.keys.sorted(), [1])
    await hosts[0].deliver(try XCTUnwrap(hosts[0].leaveFrame()))
    XCTAssertEqual(core.senders.count, 0)
  }

  /// One peer in four leaves before its connection opens. The others leave, are closed by the host, or lose their
  /// ether.
  func testNoSenderAndNoEtherIsHeldAfter1200ConnectionsHaveEnded() async throws {
    let host = try Host(), atStart = host.core.senders.count
    var ethers: [() -> Peer?] = []
    for number in 1 ... 1_200 {
      let peer = Peer(who: "visitor \(number)", on: host.medium)
      ethers.append { [weak peer] in peer }
      await peer.deliver(peer.enterFrame("sensor", id: "a\(number)"))
      if number % 4 != 0 { await peer.deliver(try XCTUnwrap(peer.nextFrame())) }
      switch number % 4 {
      case 0, 1: await peer.deliver(try XCTUnwrap(peer.leaveFrame()))
      case 2: host.visitors.last?.close()
      default: peer.end?("the cable is out")
      }
      XCTAssertLessThanOrEqual(host.core.senders.count, atStart + 1)
    }
    XCTAssertEqual(host.visitors.count, 900)
    await until { host.core.senders.count == atStart }
    XCTAssertEqual(host.core.senders.count, atStart)
    XCTAssertEqual(ethers.filter { $0() != nil }.count, 0)
  }

  /// The core holds the last reference to the ether of `alice`, and releases it when it closes her visit. The ether then
  /// uses the core, which looks again for the senders to remove.
  func testAnEtherCanUseTheCoreWhenTheCoreReleasesIt() async throws {
    let host = try Host()
    var alice: Peer? = try await host.enter("a1"), isReleased = false
    alice?.onRelease = {
      isReleased = true
      try? host.core.expose("lamp", over: host.medium)
      host.core.unexpose("lamp")
    }
    alice = nil
    XCTAssertFalse(isReleased)
    host.visitors.last?.close()
    XCTAssertTrue(isReleased)
  }

  /// The core has no time for its one-second tick between the frames.
  func testTheTableStaysSmallWhileAnAttachedEtherReportsAnotherWhoWithEachFrame() async throws {
    let host = try Host(), peer = try await host.enter("a1", who: "alice"), frame = try XCTUnwrap(peer.nextFrame())
    for number in 1 ... 1_000 {
      peer.who = "visitor \(number)"
      peer.pass(frame)
    }
    XCTAssertEqual(host.core.senders.values.map(\.who).sorted(), ["alice", "visitor 1000"])
  }
}

/// A core that exposes `sensor`, and counts the calls of its action `read`.
@MainActor private final class Host {
  let core: PortalsCore, medium = PeerMedium()
  private(set) var visitors: [Visitor] = [], reads = 0

  init(resendInterval: Duration = .seconds(1)) throws {
    core = PortalsCore(resendInterval: resendInterval)
    let read: Action = { [unowned self] _, _ in
      reads += 1
      return 21
    }
    try core.expose(
      "sensor", over: medium, allow: .everyone, actions: ["read": read],
      onOpen: { [unowned self] in visitors.append($0) })
  }

  /// Returns a visitor whose connection has opened.
  func enter(_ id: String, who: String = "") async throws -> Peer {
    let visitor = Peer(who: who, on: medium)
    await visitor.deliver(visitor.enterFrame("sensor", id: id))
    await visitor.deliver(try XCTUnwrap(visitor.nextFrame()))
    return visitor
  }
}

/// An ether that keeps `receive` when it is detached, as one does whose frames wait on the main queue.
@MainActor private final class LateEther: PortalsEther {
  private(set) var receive: (@MainActor ([UInt8]) -> Void)?
  let who = "alice"

  func attach(receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    self.receive = receive
  }

  func send(_ frame: [UInt8]) {}

  func detach() {}
}
