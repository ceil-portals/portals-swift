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
    let sensor = try await away.enter("sensor", over: medium.ether(who: "alice"), actions: ["name": { _ in "alice's phone" }])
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
    XCTAssertEqual(described, #"{"actions":{},"description":"a sensor","id":"sensor"}"#)
    XCTAssertEqual(came, ["alice"])
    sensor.close()
    home.unexpose("sensor")
  }

  func testANameExposedWithNothingSaidAboutWhoGetsInLetsNobodyIn() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    try home.expose("sensor", over: medium, actions: ["read": { _, _ in 21 }])
    var entered = "let in"
    do { _ = try await away.enter("sensor", over: medium.ether(who: "alice")) } catch { entered = "\(error)" }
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
    let sensor = try await away.enter("sensor", over: medium.ether(who: "alice"))
    let read = await outcome { try await sensor.call("read") }
    let rename = await outcome { try await sensor.call("rename") }
    sensor.close()
    var entered = "let in"
    do { _ = try await away.enter("sensor", over: medium.ether(who: "bob")) } catch { entered = "\(error)" }
    XCTAssertEqual(read, "21")
    XCTAssertEqual(rename, "denied")
    XCTAssertEqual(entered, "denied")
    XCTAssertEqual(asked, ["alice @enter", "alice read", "alice rename", "bob @enter"])
    home.unexpose("sensor")
  }

  func testDescribingANameExposedWithAType() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    try home.expose(
      "thermostat", over: medium, description: "a thermostat", type: "env", allow: .everyone,
      actions: ["get": { _, _ in ["celsius": 18] }])
    let thermostat = try await away.enter("thermostat", over: medium.ether())
    let described = await outcome { try await thermostat.call("@describe") }
    let got = await outcome { try await thermostat.call("get", [String]()) }
    XCTAssertEqual(described, #"{"actions":{},"description":"a thermostat","id":"thermostat","type":"env"}"#)
    XCTAssertEqual(got, #"{"celsius":18}"#)
    thermostat.close()
    home.unexpose("thermostat")
  }

  func testANameThatIsNotAnIdIsRefused() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var exposed = "exposed", entered = "let in"
    do { try home.expose("two words", over: medium) } catch { exposed = "\(error)" }
    do { _ = try await away.enter("two words", over: medium.ether()) } catch { entered = "\(error)" }
    XCTAssertEqual(exposed, #"failed: "two words" is not a valid id: an id must be 1 to 36 visible ASCII characters (! to ~)"#)
    XCTAssertEqual(entered, #"failed: "two words" is not a valid id: an id must be 1 to 36 visible ASCII characters (! to ~)"#)
  }

  func testLeavingAndUnexposingEndEachSideWithGoneAndOnlyTheOtherSideIsTold() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var gone: [String] = []
    try home.expose(
      "sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 21 }],
      onClose: { visitor, why in gone.append("\(visitor.who) \(why)") })
    let sensor = try await away.enter("sensor", over: medium.ether(who: "alice"))
    sensor.close()
    let afterLeaving = await outcome { try await sensor.call("read") }
    await until { !gone.isEmpty }
    XCTAssertEqual(afterLeaving, "gone: left")
    XCTAssertEqual(gone, ["alice gone: left"])
    var told: [String] = []
    let again = try await away.enter("sensor", over: medium.ether(who: "alice"), onClose: { told.append("\($0)") })
    home.unexpose("sensor")
    await until { !told.isEmpty }
    let afterUnexposing = await outcome { try await again.call("read", timeout: .seconds(5)) }
    XCTAssertEqual(told, ["gone: closed"])
    XCTAssertEqual(afterUnexposing, "gone: closed")
    XCTAssertEqual(gone, ["alice gone: left"])
  }

  /// A host has a visitor from the first frame the visitor sends after it is accepted. If the name is unexposed
  /// before that frame, that peer is notified too.
  func testANameTakenBackBeforeTheVisitorCameInIsToldToThatFarSide() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
    var came = 0, told: [String] = []
    try home.expose("sensor", over: medium, allow: .everyone, onOpen: { _ in came += 1 })
    let sensor = try await away.enter(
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
private func json(_ value: Any?) -> String {
  guard let value else { return "nothing" }
  let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
  return data.map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
}

/// The outcome of a call: its value as JSON, or the error it threw.
@MainActor private func outcome(_ call: () async throws -> Any?) async -> String {
  do { return json(try await call()) } catch { return "\(error)" }
}

/// Waits until `done` returns true, for at most five seconds.
@MainActor private func until(_ done: () -> Bool) async {
  let start = Date()
  while !done() && Date().timeIntervalSince(start) < 5 { try? await Task.sleep(for: .milliseconds(10)) }
}
