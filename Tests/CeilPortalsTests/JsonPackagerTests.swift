// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import Foundation
import XCTest

/// Tests of `JsonPackager`, including the paradigm's test cases. The test cases are read from `examples.txt` in the
/// paradigm's repository: the folder named by the environment variable `PARADIGM`, or else the folder
/// `portals-paradigm` next to this repository.
final class JsonPackagerTests: XCTestCase {
  func testEveryValidFrameOfTheParadigmPacksAndUnpacksToTheSameBytesAndNoOtherOrDropCasePacks() {
    let sibling = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("portals-paradigm")
    let paradigm = ProcessInfo.processInfo.environment["PARADIGM"].map { URL(fileURLWithPath: $0) } ?? sibling
    let file = paradigm.appendingPathComponent("examples.txt")
    guard let examples = try? String(contentsOf: file, encoding: .utf8) else {
      return XCTFail(
        "cannot read the paradigm's test cases from \(file.path): set PARADIGM to the folder of the paradigm's "
          + "repository, or clone that repository next to this one")
    }
    let lines = examples.split(separator: "\n").filter { !$0.hasPrefix("#") }
    XCTAssertEqual(lines.first, "frames 1")
    var valid = 0
    for line in lines.dropFirst() {
      let fields = line.split(separator: " ", maxSplits: 2).map(String.init)
      let bytes = hex(fields[1]), name = fields[2]
      switch fields[0] {
      case "valid":
        let text = JsonPackager.pack(bytes)
        XCTAssertNotNil(text, name)
        XCTAssertEqual(text.flatMap(JsonPackager.unpack), bytes, name)
        valid += 1
      case "other", "drop":  // a frame of another version, or bytes that are not a frame
        XCTAssertNil(JsonPackager.pack(bytes), name)
      default:
        XCTFail("not a test case: \(line)")
      }
    }
    XCTAssertGreaterThan(valid, 0)
  }

  /// The frame from the section "The frame as text and as bytes" of the paradigm's README, in both forms.
  func testTheParadigmFramePacksToItsTextAndUnpacksToItsBytes() {
    let text = #"{"from":"sensor","to":"3a1aa6e23fe54021","sync":3,"queue":[{"index":40963,"reply":3,"payload":{"celsius":21}}]}"#
    let bytes = hex("85006673656e736f7270336131616136653233666535343032310381518419a00303004aa16763656c7369757315")
    XCTAssertEqual(JsonPackager.pack(bytes), text)
    XCTAssertEqual(JsonPackager.unpack(text), bytes)
  }

  /// Only the key `v` of the frame itself states that the frame is of another version.
  func testAFrameWithTheKeyVInAPayloadPacksToTheSameText() {
    let text = #"{"from":"a1","to":"sensor","sync":5,"queue":[{"index":2,"call":"echo","payload":{"v":2}}]}"#
    XCTAssertEqual(JsonPackager.unpack(text).flatMap(JsonPackager.pack), text)
  }

  /// Results close to the largest that `portals_json.h` allows: 3 bytes of a frame for each byte of text, and 15 bytes
  /// of text for each byte of a frame.
  func testTheLongestResultsFit() {
    // Each `1.5` in the text is 4 bytes with its comma, and becomes a 64-bit float, which takes 9 bytes.
    let numbers = Array(repeating: "1.5", count: 2_000).joined(separator: ",")
    let text = #"{"from":"a1","to":"s","sync":0,"queue":[{"index":1,"call":"c","payload":["# + numbers + "]}]}"
    XCTAssertGreaterThan(JsonPackager.unpack(text)?.count ?? 0, 2 * text.utf8.count)
    // Each 6-byte entry is a reply whose payload has no JSON form. It is packed as an error reply of 88 characters,
    // plus a comma.
    let bytes = hex("850062613161730098ff" + String(repeating: "458417170040", count: 255))
    XCTAssertGreaterThan(JsonPackager.pack(bytes)?.utf8.count ?? 0, 14 * bytes.count)
  }

  func testTextThatIsNotAFrameUnpacksToNil() {
    for text in [
      "", "not JSON", #"["to","hub"]"#, #"{"from":"a1","to":"sensor"}"#,
      #"{"from":"sensor","to":"a1","sync":4,"queue":[],"error":{"code":"gone"}}"#,
      #"{"from":"a 1","to":"sensor","sync":0,"queue":[]}"#,
    ] {
      XCTAssertNil(JsonPackager.unpack(text), text)
    }
  }

  /// Payloads that a core with the default `maxDepth` cannot read, as JSON text. The packager converts the one of 65
  /// levels. It does not convert the one of 513 levels, or a number too large for a 64-bit float.
  private let notRead = [nested(65), nested(513), "1e999", #"{"celsius":[21,-1e999]}"#]

  /// The action returns its payload. The next call has a payload of 64 levels.
  @MainActor func testACallWithAPayloadThatIsNotReadGetsFailedAndTheNextCallRuns() async throws {
    let medium = PeerMedium(), core = PortalsCore(), visitor = Peer(on: medium)
    var ran = 0, closes: [String] = [], index = 1
    let echo: Action = { payload, _ in
      ran += 1
      return payload
    }
    try core.expose(
      "sensor", over: medium, allow: .everyone, actions: ["echo": echo], onClose: { closes.append("\($1)") })
    await visitor.deliver(visitor.enterFrame("sensor", id: "a1"))
    /// Calls `echo` with a payload, and returns the error or the payload of the reply. All of them are JSON text.
    func reply(to payload: String) async throws -> String {
      index += 1
      await visitor.deliver(try arrived(visitor.nextFrame([["call": "echo", "payload": 0]]), payload))
      let reply = { (visitor.newest?["queue"] as? [[String: Any]])?.last { $0["reply"] as? Int == index } }
      await until { reply() != nil }
      return json(reply()?["error"] ?? reply()?["payload"])
    }
    for (number, payload) in notRead.enumerated() {
      let failed = try await reply(to: payload)
      XCTAssertEqual(failed, #"{"code":"failed","message":"the payload cannot be read"}"#, payload)
      XCTAssertEqual(ran, number, payload)
      let next = try await reply(to: nested(64))
      XCTAssertEqual(next, nested(64), "after \(payload)")
      XCTAssertEqual(ran, number + 1)
    }
    XCTAssertEqual(closes, [])
    core.unexpose("sensor")
  }

  @MainActor func testAReplyWithAPayloadThatIsNotReadFailsItsCallAndTheNextCallGetsItsReply() async throws {
    let core = PortalsCore(), host = Peer(on: PeerMedium())
    let sensor = try await host.accept(Task { try await core.open("sensor", over: host) })
    var index = 1
    /// Calls `read`, and replies to it with a payload, as JSON text. Returns the outcome of the call.
    func read(_ payload: String) async throws -> String {
      index += 1
      let reading = Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } }
      await until { (host.newest?["queue"] as? [[String: Any]])?.last?["index"] as? Int == index }
      host.pass(try arrived(host.nextFrame([["reply": index, "payload": 0]]), payload))
      return await reading.value
    }
    for payload in notRead {
      let failed = try await read(payload), next = try await read(nested(64))
      XCTAssertEqual(failed, "failed: the payload cannot be read", payload)
      XCTAssertEqual(next, nested(64), "after \(payload)")
    }
    XCTAssertNil(sensor.endReason)
    sensor.close()
  }

  /// The core does not read the payload of the reply to `@enter`.
  @MainActor func testAReplyToEnterWithAPayloadThatIsNotReadOpensTheVisit() async throws {
    for payload in notRead {
      let core = PortalsCore(), host = Peer(on: PeerMedium())
      let entering = Task { await outcome { try await core.open("sensor", over: host).name } }
      await until { host.newest != nil }
      host.pass(try arrived(host.nextFrame([["reply": 1, "payload": 0]]), payload))
      let entered = await entering.value
      XCTAssertEqual(entered, #""sensor""#, payload)
      core.detach(host)
    }
  }
}

/// An array inside other arrays, as JSON text.
private func nested(_ levels: Int) -> String {
  String(repeating: "[", count: levels) + String(repeating: "]", count: levels)
}

/// Returns a frame as it arrives over a medium that carries text, with `payload` instead of the payload 0 in it.
private func arrived(_ frame: [UInt8]?, _ payload: String) throws -> [UInt8] {
  let text = try XCTUnwrap(frame.flatMap(JsonPackager.pack))
  let withPayload = text.replacingOccurrences(of: #""payload":0"#, with: #""payload":"# + payload)
  return try XCTUnwrap(JsonPackager.unpack(withPayload))
}

/// Converts hex digits to bytes, two digits per byte.
private func hex(_ digits: String) -> [UInt8] {
  let digits = Array(digits.utf8)
  return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(decoding: digits[$0 ..< $0 + 2], as: UTF8.self), radix: 16)! }
}
