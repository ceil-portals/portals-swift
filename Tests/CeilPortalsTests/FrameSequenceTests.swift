// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import Foundation
import XCTest

/// Fuzz tests of a core against sequences of frames. The frames of a sequence depend on what the core has sent, and
/// between them an application uses the core: it exposes and unexposes names, opens and closes connections, and calls.
@MainActor final class FrameSequenceTests: XCTestCase {
  /// Each sequence is 2 to 8 frames, from three peers, into a separate core. After each frame, the callbacks of the
  /// application must match what it has seen and done. After the last one, a new visitor must be able to enter and
  /// call. Then the application unexposes every name: every connection to it must have ended, and the core must use no
  /// ether except those of the application's own visits. When those are detached, every `open` and `call` must return.
  func testAfterEachSequenceTheCallbacksAreConsistentAndANewVisitorGetsAReply() async throws {
    let cases = try Cases().frames
    var generator = Generator(seed: 6), frames = 0, sequences = 0, visitors = 0, digest = Digest()
    coreNumbers = Generator(seed: 7)
    defer { coreNumbers = nil }
    while frames < fuzzInputs / 10 {
      let application = Application()
      var history: [(sender: String, frame: [UInt8])] = []
      sequences += 1
      for _ in 1 ... Int.random(in: 2 ... 8, using: &generator) {
        application.act(using: &generator)
        let peer = application.peers.randomElement(using: &generator)!
        var frame = peer.frame(using: &generator)
        switch Int.random(in: 0 ..< 8, using: &generator) {
        case 0: frame = history.randomElement(using: &generator)?.frame ?? frame  // again, or from another sender
        case 1: frame = cases.randomElement(using: &generator)!.bytes
        case 2, 3, 4: frame = generator.mutated([Case(packed: frame)])
        default: break
        }
        history.append((peer.who, frame))
        await peer.deliver(frame)
        await application.turn()
        application.compare()
        frames += 1
      }
      await application.replyToANewVisitor()
      await application.finish()
      guard application.problems.isEmpty else {
        let sent = history.map { "\($0.sender) \($0.frame.map { String(format: "%02x", $0) }.joined())" }
        return XCTFail("sequence \(sequences): \(application.problems), after \(application.acts) and \(sent)")
      }
      visitors += application.visitors.count
      application.peers.flatMap(\.sent).forEach { digest.add($0) }
    }
    print("sequences: \(sequences) of \(frames) frames, \(visitors) visitors, digest \(digest)")
  }
}

/// An application that uses a core, and compares what the callbacks report with what it has seen and done.
@MainActor private final class Application {
  let core = PortalsCore(), medium = PeerMedium()
  private(set) var peers: [Peer]
  /// The visitors whose connection opened, in order.
  private(set) var visitors: [Visitor] = []
  /// The connections of `visitors` that ended: `onClose` reported it, or the application ended them itself.
  private var ended: Set<UInt32> = []
  private var visits: [Visit] = []
  /// The number of `open` and `call` that have not returned.
  private var waiting = 0
  /// What the application did between the frames, and what it found wrong, for the message of a failed test.
  private(set) var acts: [String] = [], problems: [String] = []

  private static let names = ["sensor", "lamp", "~"]

  init() {
    let medium = medium
    peers = ["alice", "bob", ""].map { Peer(who: $0, on: medium) }
    expose("sensor")
  }

  /// Does one of the things that an application can do at any time.
  func act(using generator: inout Generator) {
    let name = Self.names.randomElement(using: &generator)!, peer = peers.randomElement(using: &generator)!
    let visitor = visitors.last { $0.endReason == nil }
    let visit = visits.last { $0.host != nil && $0.host?.endReason == nil }
    let act = Int.random(in: 0 ..< 20, using: &generator)
    acts.append("\(act) \(name)")
    switch act {
    case 0, 1: expose(name)
    case 2: unexpose(name)
    case 3, 4, 5: open(name, over: peer)
    case 6:
      guard let visitor else { break }
      ended.insert(visitor.connection)
      visitor.close()
    case 7:
      visit?.isOver = true
      visit?.host?.close()
    case 8, 9: if let visitor { wait { _ = try await visitor.call("ring", 1) } }
    case 10, 11: if let host = visit?.host { wait { _ = try await host.call("read") } }
    case 12: core.detach(peer)
    case 13: peer.end?("the peer is gone")
    case 14: medium.end?("the medium is gone")
    case 15: peer.pass([])  // the medium may have lost frames
    default: break
    }
  }

  /// Lets the main actor run its other tasks. A task that was just created, such as the one that runs an action, has
  /// run when one `yield` returns. A task that was resumed, such as an `open` that was accepted, may need a few more.
  func turn() async {
    for _ in 0 ..< (waiting == 0 ? 1 : 10) { await Task.yield() }
  }

  /// Compares each visitor with the callbacks.
  func compare() {
    for visitor in visitors where (visitor.endReason != nil) != ended.contains(visitor.connection) {
      let state = visitor.endReason == nil ? "is open after" : "ended without"
      problems.append("connection \(visitor.connection) \(state) onClose")
    }
  }

  /// Checks that a new visitor can enter, and gets the reply to its call. Then the visitor leaves.
  func replyToANewVisitor() async {
    expose("sensor")  // throws if it is still exposed
    let visitor = Peer(who: "carol", on: medium)
    peers.append(visitor)
    await visitor.deliver(visitor.enterFrame("sensor", id: "carol"))
    guard let call = visitor.nextFrame([["call": "read"]]) else { return problems.append("a new visitor cannot enter") }
    await visitor.deliver(call)
    await turn()
    let reply = (visitor.newest?["queue"] as? [[String: Any]])?.last
    if reply?["reply"] as? Int != 2 || reply?["payload"] as? Int != 21 {
      problems.append("a new visitor gets no reply")
    }
    visitor.leaveFrame().map(visitor.pass)
  }

  /// Unexposes every name, then detaches every ether, and checks what is left after each.
  func finish() async {
    Self.names.forEach(unexpose)
    compare()
    if visitors.contains(where: { $0.endReason == nil }) { problems.append("a connection is still open") }
    for peer in peers where peer.isAttached && !visits.contains(where: { $0.peer === peer && !$0.isOver }) {
      problems.append("the ether of \"\(peer.who)\" is attached, and has no connection")
    }
    peers.forEach(core.detach)
    for _ in 0 ..< 100 where waiting > 0 { await Task.yield() }
    await until { waiting == 0 }
    if waiting > 0 { problems.append("\(waiting) of open and call have not returned") }
  }

  private func expose(_ name: String) {
    try? core.expose(
      name, over: medium, allow: Allow { _, action in action != "rename" },
      actions: [
        "read": { _, _ in 21 }, "echo": { payload, _ in payload },
        "ask": { [unowned self] _, visitor in
          waiting += 1
          defer { waiting -= 1 }
          return try await visitor.call("ring")
        },
      ],
      onOpen: { [unowned self] visitor in
        if visitors.contains(where: { $0.connection == visitor.connection }) {
          problems.append("a second onOpen for connection \(visitor.connection)")
        }
        visitors.append(visitor)
      },
      onClose: { [unowned self] visitor, _ in
        if !visitors.contains(where: { $0 === visitor }) || !ended.insert(visitor.connection).inserted {
          problems.append("onClose for connection \(visitor.connection), which is not open")
        }
      })
  }

  private func unexpose(_ name: String) {
    ended.formUnion(visitors.filter { $0.name == name && $0.endReason == nil }.map(\.connection))
    core.unexpose(name)
  }

  /// Enters a name over the ether of a peer. If the peer rejects this side, `open` throws, and `onClose` is not called.
  private func open(_ name: String, over peer: Peer) {
    let visit = Visit(over: peer)
    let onClose: @MainActor (PortalError) -> Void = { [unowned self] _ in
      if visit.isOver { problems.append("onClose for a visit to \(name) that is over") }
      visit.isOver = true
    }
    visits.append(visit)
    wait { [self] in
      do {
        visit.host = try await core.open(name, over: peer, actions: ["ring": { payload in payload }], onClose: onClose)
      } catch {
        if visit.isOver { problems.append("onClose for a visit to \(name) whose open threw") }
        visit.isOver = true
      }
    }
  }

  private func wait(for call: @escaping @MainActor () async throws -> Void) {
    waiting += 1
    Task {
      try? await call()
      waiting -= 1
    }
  }
}

/// One `open` of the application.
@MainActor private final class Visit {
  let peer: Peer
  /// The host, once it has accepted the application.
  var host: HostSide?
  /// Whether `open` threw, `onClose` was called, or the application has closed the visit.
  var isOver = false

  init(over peer: Peer) {
    self.peer = peer
  }
}

extension Peer {
  /// Returns a frame that the peer may send next by the rules: the first frame of a new connection if it has none, or
  /// else a frame that replies to the core's newest call, that calls, that only acknowledges, or that leaves.
  fileprivate func frame(using generator: inout Generator) -> [UInt8] {
    let calls = (newest?["queue"] as? [[String: Any]] ?? []).filter { $0["call"] != nil }
    let entries: [[String: Any]] =
      switch Int.random(in: 0 ..< 10, using: &generator) {
      case 0: []
      case 1: [["call": "echo", "payload": ["a": [1, 2.5, NSNull()]]]]
      case 2: [["call": "ask"], ["call": "read"]]
      case 3: [["call": "rename"], ["call": "nothing"]]
      case 4: [["call": "@describe"], ["call": "@enter"], ["call": "@leave"]]
      default: calls.last.map { [["reply": $0["index"]!, "payload": 1]] } ?? [["call": "read"]]
      }
    let leave = Int.random(in: 0 ..< 12, using: &generator) == 0 ? leaveFrame() : nil
    let id = "\(who.isEmpty ? "guest" : who)-\(generator.next() % 1_000_000)"
    return leave ?? nextFrame(entries) ?? enterFrame("sensor", id: id)
  }
}
