// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

// The tests of this package, as a program: `swift run CeilPortalsChecks`. It prints one line for each check, then
// the count; the exit code is 1 if a check fails.
//
//   - The packets: the rules of the Bluetooth ether, tested against the test cases of the C library,
//     `portals-c/ether-ble/conformance/packets.json` in this package. A test case under "cut" has a frame, a `room`
//     and the packets the frame is split into. A test case under "join" has a capacity, the packets that arrive and
//     the frames that result. Bytes are in hex.
//   - The core: two cores in this program over an in-memory medium.
//   - The programs, in `Programs.swift`: a program found in PATH; another copy of this program, which this one
//     starts, exposing over `StdioEther`, with its standard error forwarded; one more copy that only waits for
//     its standard input to end; and one whose standard output is not read.
import CeilPortals
import CeilPortalsBle
import Foundation

// The copy of this program that a check starts does nothing else: its standard output carries frames.
if CommandLine.arguments.contains(startedCopy) { await runAsStartedCopy() }
if CommandLine.arguments.contains(idleCopy) { await runAsIdleCopy() }
if CommandLine.arguments.contains(unreadCopy) { await runAsUnreadCopy() }

/// This package's folder: main.swift → CeilPortalsChecks → Sources → the package.
let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent()

var checks = 0, wrong = 0

/// Prints one line for a check: ok if the actual result is the expected one.
@MainActor func check(_ label: String, _ came: String, _ expected: String) {
  checks += 1
  guard came != expected else { return print("  ok  ", label) }
  wrong += 1
  print("  FAIL", "\(label): gave \(came), expected \(expected)")
}

// ── the packets ──────────────────────────────────────────────────────────────

struct Fixture: Decodable {
  struct Cut: Decodable {
    let name: String, room: Int, frame: String, packets: [String]
  }
  struct Join: Decodable {
    let name: String, capacity: Int, packets: [String], frames: [String]
  }
  let cut: [Cut], join: [Join]
}

/// Decodes bytes from hex, or returns nil if the string is not hex.
func bytes(_ hex: String) -> [UInt8]? {
  let digits = Array(hex.utf8)
  guard digits.count % 2 == 0 else { return nil }
  var out: [UInt8] = []
  for at in stride(from: 0, to: digits.count, by: 2) {
    guard let byte = UInt8(String(decoding: digits[at ..< at + 2], as: UTF8.self), radix: 16) else { return nil }
    out.append(byte)
  }
  return out
}

func hex(_ bytes: [UInt8]) -> String {
  bytes.map { String(format: "%02x", $0) }.joined()
}

let cases = package.appendingPathComponent("portals-c/ether-ble/conformance/packets.json")
if let fixture = try? JSONDecoder().decode(Fixture.self, from: Data(contentsOf: cases)) {
  for test in fixture.cut {
    let came = bytes(test.frame).map { BlePackets.cut($0, room: test.room).map(hex).joined(separator: " ") }
    check("cut: \(test.name)", came ?? "hex that cannot be read", test.packets.joined(separator: " "))
  }
  for test in fixture.join {
    let packets = test.packets.compactMap(bytes)
    var joined = BleJoined(capacity: test.capacity)
    let came = packets.count == test.packets.count ? packets.compactMap { joined.take($0) }.map(hex) : nil
    check("join: \(test.name)", came?.joined(separator: " ") ?? "hex that cannot be read", test.frames.joined(separator: " "))
  }
} else {
  check("packets: the cases", "nothing read", cases.path)
}

// ── the core ─────────────────────────────────────────────────────────────────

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

/// Entering, calling, a reply and an error, and the host calling the visitor back.
@MainActor func enteringAndCalling() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  var came: [String] = []
  do {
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
    check("open: let in by everyone", sensor.name, "sensor")
    check("call: a reply", await outcome { try await sensor.call("read") }, #"{"celsius":21}"#)
    check(
      "call: a payload, and its value", await outcome { try await sensor.call("echo", sample) },
      #"{"a":1,"b":[true,null,-3,1.5],"c":"héllo ✓"}"#)
    check("call: an error the action throws", await outcome { try await sensor.call("rename") }, "denied: not yours")
    check("call: an action that is not there", await outcome { try await sensor.call("nothing") }, "unknown")
    check("call: the host calls the visitor back", await outcome { try await sensor.call("ask") }, #""alice's phone""#)
    check(
      "@describe: with no type", await outcome { try await sensor.call("@describe") },
      #"{"actions":{"ask":{},"echo":{},"read":{},"rename":{}},"description":"a sensor","id":"sensor"}"#)
    check("onOpen: who came in", came.joined(separator: ", "), "alice")
    sensor.close()
  } catch {
    check("open: let in by everyone", "\(error)", "let in")
  }
  home.unexpose("sensor")
}

/// Tables of actions kept in variables: written as a literal, filled by name, and with an action removed by name.
@MainActor func tablesInVariables() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  var actions: Actions = ["rename": { _, _ in nil }]
  actions["ask"] = { _, visitor in try await visitor.call("name") }
  actions["rename"] = nil
  var mine: VisitorActions = [:]
  mine["name"] = { _ in "alice's phone" }
  do {
    try home.expose("sensor", over: medium, allow: .everyone, actions: actions)
    let sensor = try await away.open("sensor", over: medium.ether(who: "alice"), actions: mine)
    check(
      "tables: an action set by name calls back one the visitor set by name",
      await outcome { try await sensor.call("ask") }, #""alice's phone""#)
    check("tables: an action taken out by name", await outcome { try await sensor.call("rename") }, "unknown")
    check("tables: what a name holds", "\(actions["ask"] != nil), \(actions["rename"] != nil)", "true, false")
    sensor.close()
  } catch {
    check("tables: let in by everyone", "\(error)", "let in")
  }
  home.unexpose("sensor")
}

/// A name exposed without an `allow` rule accepts nobody.
@MainActor func nobodyUnlessSaid() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  try? home.expose("sensor", over: medium, actions: ["read": { _, _ in 21 }])
  var entered = "let in"
  do { _ = try await away.open("sensor", over: medium.ether(who: "alice")) } catch { entered = "\(error)" }
  check("open: denied where nothing says who gets in", entered, "denied")
  home.unexpose("sensor")
}

/// `allow` is called for every call into the name, starting with the call that enters.
@MainActor func askedForEveryCall() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  var asked: [String] = []
  try? home.expose(
    "sensor", over: medium,
    allow: Allow { who, action in
      asked.append("\(who) \(action)")
      return who == "alice" && action != "rename"
    },
    actions: ["read": { _, _ in 21 }, "rename": { _, _ in nil }])
  do {
    let sensor = try await away.open("sensor", over: medium.ether(who: "alice"))
    check("allow: a call it lets through", await outcome { try await sensor.call("read") }, "21")
    check("allow: a call it does not", await outcome { try await sensor.call("rename") }, "denied")
    sensor.close()
  } catch {
    check("allow: alice is let in", "\(error)", "let in")
  }
  var entered = "let in"
  do { _ = try await away.open("sensor", over: medium.ether(who: "bob")) } catch { entered = "\(error)" }
  check("allow: bob is not let in", entered, "denied")
  check(
    "allow: asked for every call, entering first", asked.joined(separator: ", "),
    "alice @enter, alice read, alice rename, bob @enter")
  home.unexpose("sensor")
}

/// What `@describe` returns for a name exposed with a type.
@MainActor func describedWithAType() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  try? home.expose(
    "thermostat", over: medium, description: "a thermostat", type: "space", allow: .everyone,
    actions: ["get": { _, _ in ["celsius": 18] }])
  do {
    let thermostat = try await away.open("thermostat", over: medium.ether())
    check(
      "@describe: with a type", await outcome { try await thermostat.call("@describe") },
      #"{"actions":{},"description":"a thermostat","id":"thermostat","type":"space"}"#)
    check("call: an action of a name with a type", await outcome { try await thermostat.call("get", [String]()) }, #"{"celsius":18}"#)
    thermostat.close()
  } catch {
    check("@describe: with a type", "\(error)", "let in")
  }
  home.unexpose("thermostat")
}

/// What `@describe` returns for a visitor: what the visitor provided when it entered, with no id. The host calls it
/// from its action `caller`, so the description returns to the visitor as the result of that call.
@MainActor func describedVisitors() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  try? home.expose(
    "sensor", over: medium, allow: .everyone,
    actions: ["caller": { _, visitor in try await visitor.call("@describe") }])
  do {
    let phone = try await away.open(
      "sensor", over: medium.ether(), description: "alice's phone",
      actions: ["ring": { _ in nil }, "vibrate": { _ in nil }])
    let lamp = try await away.open(
      "sensor", over: medium.ether(), description: "a lamp", type: "space", actions: ["get": { _ in 1 }])
    let bare = try await away.open("sensor", over: medium.ether())
    check(
      "@describe of a visitor: with no type", await outcome { try await phone.call("caller") },
      #"{"actions":{"ring":{},"vibrate":{}},"description":"alice's phone"}"#)
    check(
      "@describe of a visitor: with a type", await outcome { try await lamp.call("caller") },
      #"{"actions":{},"description":"a lamp","type":"space"}"#)
    check(
      "@describe of a visitor: with no actions", await outcome { try await bare.call("caller") },
      #"{"actions":{},"description":""}"#)
    [phone, lamp, bare].forEach { $0.close() }
  } catch {
    check("@describe of a visitor: let in", "\(error)", "let in")
  }
  home.unexpose("sensor")
}

/// Four simultaneous calls whose replies are about 6,000 bytes each: a connection's queue holds two of them at a
/// time. A host accepts a call only while none of its own entries is waiting to be acknowledged, so each action
/// waits a moment before it returns: the host has accepted all four calls when it makes the first reply, and two
/// replies do not fit.
@MainActor func answersThatFindNoRoom() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  let answer = String(repeating: "x", count: 6000)
  try? home.expose(
    "sensor", over: medium, allow: .everyone,
    actions: [
      "read": { _, _ in
        try await Task.sleep(for: .milliseconds(50))
        return answer
      }
    ])
  do {
    let sensor = try await away.open("sensor", over: medium.ether())
    let calls = (1 ... 4).map { _ in Task { await outcome { try await sensor.call("read", timeout: .seconds(10)) } } }
    var came: [String] = []
    for call in calls {
      let value = await call.value
      came.append(value == json(answer) ? "whole" : value)
    }
    check(
      "call: four answers that find no room together, each whole", came.joined(separator: ", "),
      "whole, whole, whole, whole")
    sensor.close()
  } catch {
    check("call: four answers that find no room together, each whole", "\(error)", "let in")
  }
  home.unexpose("sensor")
}

/// A name is an id in the frames, 1 to 36 visible ASCII characters: the core accepts no other names.
@MainActor func namesAreIds() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  var exposed = "exposed", entered = "let in"
  do { try home.expose("two words", over: medium) } catch { exposed = "\(error)" }
  do { _ = try await away.open("two words", over: medium.ether()) } catch { entered = "\(error)" }
  let refused = #"failed: "two words" is not a valid id: an id must be 1 to 36 visible ASCII characters (! to ~)"#
  check("expose: a name that is not an id", exposed, refused)
  check("open: a name that is not an id", entered, refused)
}

/// One core exposes 4 names at the same time, and holds 16 connections at the same time, entered and hosted
/// together: one more is rejected, and the error states the limit.
@MainActor func everyPlaceTaken() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  let names = ["a", "b", "c", "d"]
  var fifth = "exposed", refused = "nothing refused"
  for name in names { try? home.expose(name, over: medium, allow: .everyone) }
  do { try home.expose("e", over: medium) } catch { fifth = "\(error)" }
  check("expose: a fifth name", fifth, "failed: limit reached: a core can expose at most 4 names")
  var sides: [HostSide] = []
  do {
    let ether = medium.ether()
    for _ in 1 ... 17 { sides.append(try await away.open("a", over: ether)) }
  } catch {
    refused = "\(error)"
  }
  check(
    "open: a seventeenth connection of one core", "\(sides.count) let in, then \(refused)",
    "16 let in, then failed: limit reached: a core can hold at most 16 connections")
  sides.forEach { $0.close() }
  for name in names { home.unexpose(name) }
}

/// A visitor leaves, and the host unexposes a name: each side ends with `gone`, and only the other side is notified.
@MainActor func leavingAndUnexposing() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  var gone: [String] = []
  try? home.expose(
    "sensor", over: medium, allow: .everyone, actions: ["read": { _, _ in 21 }],
    onClose: { visitor, why in gone.append("\(visitor.who) \(why)") })
  do {
    let sensor = try await away.open("sensor", over: medium.ether(who: "alice"))
    sensor.close()
    check("close: a call after it", await outcome { try await sensor.call("read") }, "gone: left")
    await until { !gone.isEmpty }
    check("close: the host is told", gone.joined(separator: ", "), "alice gone: left")
    var told: [String] = []
    let again = try await away.open("sensor", over: medium.ether(who: "alice"), onClose: { told.append("\($0)") })
    home.unexpose("sensor")
    await until { !told.isEmpty }
    check("unexpose: the visitor is told", told.joined(separator: ", "), "gone: closed")
    check(
      "unexpose: a call after it", await outcome { try await again.call("read", timeout: .seconds(5)) }, "gone: closed")
    check("unexpose: the host is not told what it did itself", gone.joined(separator: ", "), "alice gone: left")
  } catch {
    check("close: let in", "\(error)", "let in")
  }
}

/// An ether that sends its first frame and none after it: a peer that is accepted, but whose next frame the host
/// does not receive.
@MainActor final class OneFrameEther: PortalsEther {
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

/// A host has a visitor from the first frame the visitor sends after it is accepted. If the name is unexposed
/// before that frame, that peer is notified too.
@MainActor func takenBackBeforeTheVisitorCameIn() async {
  let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore()
  var came = 0, told: [String] = []
  try? home.expose("sensor", over: medium, allow: .everyone, onOpen: { _ in came += 1 })
  do {
    let sensor = try await away.open(
      "sensor", over: OneFrameEther(medium.ether(who: "alice")), onClose: { told.append("\($0)") })
    home.unexpose("sensor")
    await until { !told.isEmpty }
    check("unexpose: a far side that was let in and has not come in is told", told.joined(separator: ", "), "gone: closed")
    check("unexpose: the host had not seen it come in", "\(came)", "0")
    check(
      "unexpose: a call of that far side after it",
      await outcome { try await sensor.call("read", timeout: .seconds(5)) }, "gone: closed")
  } catch {
    check("unexpose: a far side that was let in and has not come in is told", "\(error)", "let in")
  }
}

await enteringAndCalling()
await tablesInVariables()
await nobodyUnlessSaid()
await askedForEveryCall()
await describedWithAType()
await describedVisitors()
await answersThatFindNoRoom()
await namesAreIds()
await everyPlaceTaken()
await leavingAndUnexposing()
await takenBackBeforeTheVisitorCameIn()
await foundInPath()
await startedByAnother()
await idleUntilInputEnds()
await startedAndNotRead()
print(wrong == 0 ? "PASS, \(checks) checks" : "FAIL, \(wrong) of \(checks) checks")
exit(wrong == 0 ? 0 : 1)
