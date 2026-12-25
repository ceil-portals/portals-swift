// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import Foundation
import XCTest

/// Tests of the core's Swift API: two cores in one process over an in-memory medium. The test program
/// `CeilPortalsChecks` tests the same things.
@MainActor final class CeilPortalsTests: XCTestCase {
  func testEnteringCallingAReplyAnErrorAndTheHostCallingTheVisitorBack() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var came: [String] = []
    try home.expose(
      "sensor", over: medium, description: "a sensor", allow: .everyone,
      actions: [
        "read": { _, _ in ["celsius": 21] },
        "echo": { payload, _ in payload },
        "rename": { _, _ in throw PortalError(code: "denied", message: "not yours") },
        "ask": { _, visitor in try await visitor.call("name") },
      ],
      onOpen: { came.append($0.who) })
    let sensor = try await away.open("sensor", over: medium.ether(who: "alice"), actions: ["name": { _ in "alice's phone" }])
    let sample: [String: Any] = ["a": 1, "b": [true, NSNull(), -3, 1.5], "c": "héllo ✓"]
    let read = await outcome { try await sensor.call("read") }
    let echo = await outcome { try await sensor.call("echo", sample) }
    let rename = await outcome { try await sensor.call("rename") }
    let nothing = await outcome { try await sensor.call("nothing") }
    let ask = await outcome { try await sensor.call("ask") }
    let described = await outcome { try await sensor.call("@describe") }
    XCTAssertEqual(sensor.name, "sensor")
    XCTAssertEqual(read, #"{"celsius":21}"#)
    XCTAssertEqual(echo, #"{"a":1,"b":[true,null,-3,1.5],"c":"héllo ✓"}"#)
    XCTAssertEqual(rename, "denied: not yours")
    XCTAssertEqual(nothing, "unknown")
    XCTAssertEqual(ask, #""alice's phone""#)
    XCTAssertEqual(
      described, #"{"actions":{"ask":{},"echo":{},"read":{},"rename":{}},"description":"a sensor","id":"sensor"}"#)
    XCTAssertEqual(came, ["alice"])
    sensor.close()
    home.unexpose("sensor")
  }

  func testANameExposedWithNothingSaidAboutWhoGetsInLetsNobodyIn() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    try home.expose("sensor", over: medium, actions: ["read": { _, _ in 21 }])
    var entered = "let in"
    do { _ = try await away.open("sensor", over: medium.ether(who: "alice")) } catch { entered = "\(error)" }
    XCTAssertEqual(entered, "denied")
    home.unexpose("sensor")
  }

  func testAllowIsAskedForEveryCallIntoTheNameEnteringFirst() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var asked: [String] = []
    try home.expose(
      "sensor", over: medium,
      allow: Allow { who, action in
        asked.append("\(who) \(action)")
        return who == "alice" && action != "rename"
      },
      actions: ["read": { _, _ in 21 }, "rename": { _, _ in nil }])
    let sensor = try await away.open("sensor", over: medium.ether(who: "alice"))
    let read = await outcome { try await sensor.call("read") }
    let rename = await outcome { try await sensor.call("rename") }
    sensor.close()
    var entered = "let in"
    do { _ = try await away.open("sensor", over: medium.ether(who: "bob")) } catch { entered = "\(error)" }
    XCTAssertEqual(read, "21")
    XCTAssertEqual(rename, "denied")
    XCTAssertEqual(entered, "denied")
    XCTAssertEqual(asked, ["alice @enter", "alice read", "alice rename", "bob @enter"])
    home.unexpose("sensor")
  }

  func testDescribingANameExposedWithAType() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    try home.expose(
      "thermostat", over: medium, description: "a thermostat", type: "space", allow: .everyone,
      actions: ["get": { _, _ in ["celsius": 18] }])
    let thermostat = try await away.open("thermostat", over: medium.ether())
    let described = await outcome { try await thermostat.call("@describe") }
    let got = await outcome { try await thermostat.call("get", [String]()) }
    XCTAssertEqual(described, #"{"actions":{},"description":"a thermostat","id":"thermostat","type":"space"}"#)
    XCTAssertEqual(got, #"{"celsius":18}"#)
    thermostat.close()
    home.unexpose("thermostat")
  }

  /// The name is exposed with two actions, then with another one, then with none.
  func testDescribingANameListsTheActionsItIsExposedWithAtTheMoment() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var came: [String] = []
    for actions: Actions in [["read": { _, _ in 21 }, "rename": { _, _ in nil }], ["write": { _, _ in 22 }], [:]] {
      try home.expose("sensor", over: medium, allow: .everyone, actions: actions)
      let sensor = try await away.open("sensor", over: medium.ether())
      for action in ["@describe", "read", "write"] {
        came.append(await outcome { try await sensor.call(action, timeout: .seconds(5)) })
      }
      sensor.close()
      home.unexpose("sensor")
    }
    XCTAssertEqual(
      came,
      [
        #"{"actions":{"read":{},"rename":{}},"description":"","id":"sensor"}"#, "21", "unknown",
        #"{"actions":{"write":{}},"description":"","id":"sensor"}"#, "unknown", "22",
        #"{"actions":{},"description":"","id":"sensor"}"#, "unknown", "unknown",
      ])
  }

  /// The host calls `@describe` on each visitor from its action `caller`, so the description returns to the visitor
  /// as the result of that call.
  func testDescribingAVisitorWithNoTypeWithATypeAndWithNoActions() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    try home.expose(
      "sensor", over: medium, allow: .everyone,
      actions: ["caller": { _, visitor in try await visitor.call("@describe") }])
    let phone = try await away.open(
      "sensor", over: medium.ether(), description: "alice's phone",
      actions: ["ring": { _ in nil }, "vibrate": { _ in nil }])
    let lamp = try await away.open(
      "sensor", over: medium.ether(), description: "a lamp", type: "space", actions: ["get": { _ in 1 }])
    let bare = try await away.open("sensor", over: medium.ether())
    let withNoType = await outcome { try await phone.call("caller") }
    let withAType = await outcome { try await lamp.call("caller") }
    let withNoActions = await outcome { try await bare.call("caller") }
    XCTAssertEqual(withNoType, #"{"actions":{"ring":{},"vibrate":{}},"description":"alice's phone"}"#)
    XCTAssertEqual(withAType, #"{"actions":{},"description":"a lamp","type":"space"}"#)
    XCTAssertEqual(withNoActions, #"{"actions":{},"description":""}"#)
    [phone, lamp, bare].forEach { $0.close() }
    home.unexpose("sensor")
  }

  func testANameThatIsNotAnIdIsRefused() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var exposed = "exposed", entered = "let in"
    do { try home.expose("two words", over: medium) } catch { exposed = "\(error)" }
    do { _ = try await away.open("two words", over: medium.ether()) } catch { entered = "\(error)" }
    XCTAssertEqual(exposed, #"failed: "two words" is not a valid id: an id must be 1 to 36 visible ASCII characters (! to ~)"#)
    XCTAssertEqual(entered, #"failed: "two words" is not a valid id: an id must be 1 to 36 visible ASCII characters (! to ~)"#)
  }

  /// What the name was exposed with first stays, with its visitor.
  func testANameThatIsAlreadyExposedIsRefused() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    try home.expose("sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 21 }])
    let sensor = try await away.open("sensor", over: medium.ether())
    XCTAssertThrowsError(try home.expose("sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 22 }])) {
      XCTAssertEqual("\($0)", #"failed: "sensor" is already exposed"#)
    }
    let read = await outcome { try await sensor.call("read", timeout: .seconds(5)) }
    XCTAssertEqual(read, "21")
    home.unexpose("sensor")
  }

  /// `away` enters until it has no free slot, and then `home`, the host of all these connections, has none either. A
  /// host may assign the slot of a visitor whose connection has not opened yet to a new visitor, so the test waits
  /// until all of them have opened. No visitor is quiet, because `home` has no tick during the test.
  func testACoreHolds64ConnectionsAndTheNextOneIsRejectedUntilOneEnds() async throws {
    let medium = LocalMedium(), home = PortalsCore(resendInterval: .seconds(60)), ether = medium.ether()
    let away = PortalsCore(), other = PortalsCore()
    var opened = 0, closes: [String] = [], sides: [HostSide] = []
    try home.expose(
      "sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 21 }], onOpen: { _ in opened += 1 },
      onClose: { closes.append("\($1)") })
    for _ in 1 ... 64 { sides.append(try await away.open("sensor", over: ether)) }
    await until { opened == 64 }
    let fromAway = await outcome { try await away.open("sensor", over: ether).name }
    let fromOther = await outcome { try await other.open("sensor", over: medium.ether()).name }
    XCTAssertEqual(fromAway, "failed: limit reached: a core can hold at most 64 connections")
    XCTAssertEqual(fromOther, "failed")
    for side in sides {
      let read = await outcome { try await side.call("read", timeout: .seconds(5)) }
      XCTAssertEqual(read, "21")
    }
    XCTAssertEqual(closes, [])
    sides[0].close()
    await until { closes.count == 1 }
    let next = await outcome { try await other.open("sensor", over: medium.ether()).name }
    XCTAssertEqual(next, #""sensor""#)
    sides.forEach { $0.close() }
    home.unexpose("sensor")
  }

  /// An action's name must not be empty or start with `@`. A null character would end the name in the C core.
  func testNoSideProvidesAnActionWithANameThatIsNotAllowed() async throws {
    let medium = PeerMedium(), home = PortalsCore(), away = PortalsCore(), host = Peer(on: PeerMedium())
    for name in ["", "@read", "@", "read\0", "\0"] {
      let exposed = await outcome {
        try home.expose(
          "sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 21 }, name: { _, _ in 22 }])
        return "exposed"
      }
      let entered = await outcome {
        try await away.open("sensor", over: host, actions: [name: { _ in 1 }], timeout: .milliseconds(100)).name
      }
      let reason = "is not a valid action name: it must not be empty, start with @ or contain a null character"
      XCTAssertEqual(exposed, "failed: \(name.debugDescription) \(reason)")
      XCTAssertEqual(entered, "failed: \(name.debugDescription) \(reason)")
    }
    XCTAssertNil(medium.end, "a core hosts over the medium")
    XCTAssertEqual(host.sent, [])
  }

  /// The other side cannot read an entry with an empty name, and would end the connection.
  func testACallWithAnEmptyActionNameThrowsAndNothingIsSent() async throws {
    let core = PortalsCore(), host = Peer(on: PeerMedium())
    let sensor = try await host.accept(Task { try await core.open("sensor", over: host) }), sent = host.sent.count
    for name in ["", "\0", "read\0"] {
      let called = await outcome { try await sensor.call(name, timeout: .seconds(5)) }
      XCTAssertEqual(called, "failed: the name of an action must not be empty or contain a null character")
    }
    XCTAssertEqual(host.sent.count, sent)
    XCTAssertNil(sensor.endReason)
    let reading = Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } }
    await until { host.sent.count > sent }
    await host.deliver(try XCTUnwrap(host.nextFrame([["reply": 2, "payload": 21]])))  // the first call has the index 2
    let read = await reading.value
    XCTAssertEqual(read, "21")
    sensor.close()
  }

  func testLeavingAndUnexposingEndEachSideWithGoneAndOnlyTheOtherSideIsTold() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var gone: [String] = []
    try home.expose(
      "sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 21 }],
      onClose: { visitor, why in gone.append("\(visitor.who) \(why)") })
    let sensor = try await away.open("sensor", over: medium.ether(who: "alice"))
    sensor.close()
    let afterLeaving = await outcome { try await sensor.call("read") }
    await until { !gone.isEmpty }
    XCTAssertEqual(afterLeaving, "gone: left")
    XCTAssertEqual(gone, ["alice gone: left"])
    var told: [String] = []
    let again = try await away.open("sensor", over: medium.ether(who: "alice"), onClose: { told.append("\($0)") })
    home.unexpose("sensor")
    await until { !told.isEmpty }
    let afterUnexposing = await outcome { try await again.call("read", timeout: .seconds(5)) }
    XCTAssertEqual(told, ["gone: closed"])
    XCTAssertEqual(afterUnexposing, "gone: closed")
    XCTAssertEqual(gone, ["alice gone: left"])
  }

  /// The error that ends a connection is thrown by the `open` that waits for it, or passed to `onClose`, never both.
  func testAnOpenThatThrowsDoesNotCallOnClose() async {
    let ways: [(error: String, timeout: Duration, end: (PortalsCore, Peer) -> Void)] = [
      ("gone: left", .seconds(10), { _, host in host.leaveFrame().map(host.pass) }),
      (
        // The host accepts this side, and its ended frame arrives before `open` continues.
        "gone: left", .seconds(10),
        { _, host in
          host.nextFrame([["reply": 1]]).map(host.pass)
          host.leaveFrame().map(host.pass)
        }
      ),
      (
        // While the main thread is blocked, the timeout expires. The ended frame arrives before `open` continues.
        "timeout", .milliseconds(20),
        { _, host in
          usleep(200_000)
          Task { host.leaveFrame().map(host.pass) }
        }
      ),
      ("gone: the cable is out", .seconds(10), { _, host in host.end?("the cable is out") }),
      ("gone", .seconds(10), { core, host in core.detach(host) }),
      ("timeout", .milliseconds(50), { _, _ in }),
    ]
    for way in ways {
      let core = PortalsCore(), host = Peer(on: PeerMedium())
      var closes: [String] = []
      let opening = Task {
        await outcome {
          try await core.open("sensor", over: host, timeout: way.timeout, onClose: { closes.append("\($0)") }).name
        }
      }
      await until { host.newest != nil }
      way.end(core, host)
      let thrown = await opening.value
      XCTAssertEqual(thrown, way.error)
      XCTAssertEqual(closes, [], way.error)
    }
  }

  /// The peer ends the connection with `failed`, once as the host of this side, and once as its visitor.
  func testACallThatWaitsWhenItsConnectionEndsThrowsGoneAndOnCloseGetsTheErrorOfTheEndedFrame() async throws {
    let core = PortalsCore(), medium = PeerMedium(), host = Peer(on: PeerMedium()), peer = Peer(on: medium)
    var closes: [String] = [], entered: Visitor?
    let lamp = try await host.accept(
      Task { try await core.open("lamp", over: host, onClose: { closes.append("lamp \($0)") }) })
    try core.expose(
      "sensor", over: medium, allow: .everyone, onOpen: { entered = $0 },
      onClose: { closes.append("\($0.name) \($1)") })
    await peer.deliver(peer.enterFrame("sensor", id: "a1"))
    await peer.deliver(try XCTUnwrap(peer.nextFrame()))
    let visitor = try XCTUnwrap(entered), sent = [host.sent.count, peer.sent.count]
    let calls = [
      Task { await outcome { try await lamp.call("toggle", timeout: .seconds(5)) } },
      Task { await outcome { try await visitor.call("ring", timeout: .seconds(5)) } },
    ]
    await until { host.sent.count > sent[0] && peer.sent.count > sent[1] }
    for side in [host, peer] {
      await side.deliver(try XCTUnwrap(side.leaveFrame(["code": "failed", "message": "entry 2 cannot be read"])))
    }
    let results = [await calls[0].value, await calls[1].value]
    XCTAssertEqual(results, ["gone: entry 2 cannot be read", "gone: entry 2 cannot be read"])
    XCTAssertEqual(closes, ["lamp failed: entry 2 cannot be read", "sensor failed: entry 2 cannot be read"])
    XCTAssertEqual([lamp.endReason, visitor.endReason].map { $0?.code }, ["failed", "failed"])
    core.unexpose("sensor")
  }

  /// A host has a visitor from the first frame the visitor sends after it is accepted. If the name is unexposed
  /// before that frame, that peer is notified too.
  func testANameTakenBackBeforeTheVisitorCameInIsToldToThatFarSide() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var came = 0, told: [String] = []
    try home.expose("sensor", over: medium, allow: .everyone, onOpen: { _ in came += 1 })
    let sensor = try await away.open(
      "sensor", over: OneFrameEther(medium.ether(who: "alice")), onClose: { told.append("\($0)") })
    home.unexpose("sensor")
    await until { !told.isEmpty }
    let afterUnexposing = await outcome { try await sensor.call("read", timeout: .seconds(5)) }
    XCTAssertEqual(told, ["gone: closed"])
    XCTAssertEqual(came, 0)
    XCTAssertEqual(afterUnexposing, "gone: closed")
  }
}

/// An ether that sends its first frame and none after it: a peer that is accepted, but whose next frame the host
/// does not receive.
@MainActor private final class OneFrameEther: PortalsEther {
  private let under: any PortalsEther
  private var sent = 0

  init(_ under: any PortalsEther) {
    self.under = under
  }

  func attach(
    receive: @escaping @MainActor @Sendable ([UInt8]) -> Void, ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws {
    try under.attach(receive: receive, ended: ended)
  }

  func send(_ frame: [UInt8]) {
    sent += 1
    if sent == 1 { under.send(frame) }
  }

  func detach() {
    under.detach()
  }
}

/// A value as one line of JSON, with sorted keys, or "nothing" for no value.
func json(_ value: Any?) -> String {
  guard let value else { return "nothing" }
  let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
  return data.map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
}

/// The outcome of a call: its value as JSON, or the error it threw.
@MainActor func outcome(_ call: () async throws -> Any?) async -> String {
  do { return json(try await call()) } catch { return "\(error)" }
}

/// Waits until `done` returns true, for at most five seconds.
@MainActor func until(_ done: () -> Bool) async {
  let start = Date()
  while !done() && Date().timeIntervalSince(start) < 5 { try? await Task.sleep(for: .milliseconds(10)) }
}
