// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import XCTest

/// Tests of values that are nested as deep as a frame allows. A value can be nested 64 levels deep. A deeper one is not
/// converted, in either direction, so the other side cannot use up the stack.
@MainActor final class NestingTests: XCTestCase {
  /// The size of the largest frame that an ether of this package passes to a core: the body of an HTTP response.
  private let largestFrame = 1_048_576

  func testAPayloadIsRead64LevelsDeepAndADeeperOneThrowsFailed() throws {
    for nesting in Nesting.allCases {
      let atLimit = nesting.payload(levels: 64)
      if nesting != .mapsAsKeys { XCTAssertEqual(try pack(unpack(atLimit)), atLimit, "\(nesting)") }
      for payload in [nesting.payload(levels: 65), nesting.payload(size: largestFrame)] {
        XCTAssertThrowsError(try unpack(payload), "\(nesting), \(payload.count) bytes") {
          XCTAssertEqual("\($0)", "failed: the payload cannot be read")
        }
      }
    }
  }

  /// A byte string is read as an array of its bytes, so it is one more level.
  func testAByteStringIsReadInside63ArraysAndNotInside64() throws {
    let arrays = Nesting.arrays.payload(levels: 63).dropLast(), bytes: [UInt8] = [0x41, 7]
    XCTAssertEqual(try pack(unpack(arrays + bytes)), arrays + [0x81, 7])
    XCTAssertThrowsError(try unpack([0x81] + arrays + bytes)) {
      XCTAssertEqual("\($0)", "failed: the payload cannot be read")
    }
  }

  func testAValueIsPacked64LevelsDeepAndADeeperOneThrowsFailed() throws {
    for nesting in [Nesting.arrays, .maps] {
      XCTAssertEqual(try pack(nesting.value(levels: 64)), nesting.payload(levels: 64), "\(nesting)")
      for levels in [65, 1_000] {
        XCTAssertThrowsError(try pack(nesting.value(levels: levels)), "\(nesting), \(levels) levels") {
          XCTAssertEqual("\($0)", "failed: a value nested deeper than 64 levels cannot be sent")
        }
      }
    }
  }

  /// The JSON packager has the same limit for a value. A deeper payload becomes the byte FF, which is not a value. Text
  /// nested deeper than 128 levels is not read at all. The payload is inside 3 levels of the frame.
  func testTheJsonPackagerConvertsAPayload64LevelsDeepAndNoDeeperOne() throws {
    for (open, close) in [("[", "]"), (#"{"":"#, "}")] {
      func text(_ levels: Int) -> String {
        let payload = String(repeating: open, count: levels) + "null" + String(repeating: close, count: levels)
        return #"{"from":"a1","to":"sensor","sync":5,"queue":[{"index":2,"call":"echo","payload":\#(payload)}]}"#
      }
      let atLimit = try XCTUnwrap(JsonPackager.unpack(text(64)))
      XCTAssertEqual(JsonPackager.pack(atLimit), text(64))
      for levels in [65, 125] {
        let frame = try XCTUnwrap(JsonPackager.unpack(text(levels)), "a frame with a payload that cannot be read")
        XCTAssertEqual(frame.suffix(2), [0x41, 0xFF], "\(levels) levels")
        XCTAssertNil(JsonPackager.pack(frame), "\(levels) levels")
      }
      for levels in [126, (largestFrame - text(0).count) / (open.count + close.count)] {
        XCTAssertNil(JsonPackager.unpack(text(levels)), "\(levels) levels")
      }
    }
    for nesting in Nesting.allCases {
      let frame = frame(calling: nesting, levels: nil, index: 2, sync: 5)
      XCTAssertEqual(frame.count, largestFrame)
      XCTAssertNil(JsonPackager.pack(frame), "\(nesting)")
    }
  }

  /// The action returns its payload, so the payload is read and packed again.
  func testACallWithTheDeepestPayloadThatFitsGetsFailedAndTheNextCallGetsItsReply() async throws {
    let medium = PeerMedium(), core = PortalsCore(), visitor = Peer(on: medium)
    try core.expose("sensor", over: medium, allow: .everyone, actions: ["echo": { payload, _ in payload }])
    await visitor.deliver(visitor.enterFrame("sensor", id: "a1"))
    var index = 1
    /// Calls `echo`, waits for the reply, and returns the frame that carries it.
    func echo(_ nesting: Nesting, levels: Int?) async throws -> [UInt8] {
      let entries = { visitor.newest?["queue"] as? [[String: Any]] ?? [] }
      let sync = try XCTUnwrap(entries().last?["index"] as? Int)
      index += 1
      await visitor.deliver(frame(calling: nesting, levels: levels, index: index, sync: sync))
      await until { entries().last?["reply"] as? Int == index }
      return try XCTUnwrap(visitor.sent.last)
    }
    for nesting in Nesting.allCases {
      let deepest = try await echo(nesting, levels: nil)
      let failed = #""error":{"code":"failed","message":"the payload cannot be read"}"#
      XCTAssertEqual(JsonPackager.pack(deepest)?.contains(failed), true, "\(nesting)")
      let atLimit = try await echo(.arrays, levels: 64)
      XCTAssertEqual(Array(atLimit.suffix(65)), Nesting.arrays.payload(levels: 64), "after \(nesting)")
    }
    core.unexpose("sensor")
  }

  func testACallWhoseReplyHasTheDeepestPayloadThatFitsThrowsFailedAndTheConnectionStaysOpen() async throws {
    let core = PortalsCore(), host = Peer(on: PeerMedium())
    let sensor = try await host.accept(Task { try await core.open("sensor", over: host) })
    let id = try XCTUnwrap(host.newest?["from"] as? String)
    for (call, nesting) in zip(2..., Nesting.allCases) {
      let reading = Task { await outcome { try await sensor.call("read", timeout: .seconds(5)) } }
      await until { (host.newest?["queue"] as? [[String: Any]])?.last?["index"] as? Int == call }
      // [0, "sensor", id, call, [<[call, call, 0, <payload>]>]]: the host's own entries count from 1, for `@enter`.
      let reply = [0x84, UInt8(call), UInt8(call), 0] + wrapped(nesting.payload(size: largestFrame - 100))
      await host.deliver([0x85, 0] + text("sensor") + text(id) + [UInt8(call), 0x81] + wrapped(reply))
      let read = await reading.value
      XCTAssertEqual(read, "failed: the payload cannot be read", "\(nesting)")
    }
    XCTAssertNil(sensor.endReason)
    sensor.close()
  }

  /// Returns the frame `[0, "a1", "sensor", sync, [<[index, "echo", <payload>]>]]`.
  ///
  /// - Parameters:
  ///   - nesting: How the payload is nested.
  ///   - levels: How deep it is nested, or nil for as deep as `largestFrame` allows.
  private func frame(calling nesting: Nesting, levels: Int?, index: Int, sync: Int) -> [UInt8] {
    let head = [0x85, 0] + text("a1") + text("sensor") + [0x1A] + bigEndian(sync) + [0x81]
    let entry = [0x83, UInt8(index)] + text("echo"), room = largestFrame - head.count - 5 - entry.count - 5
    return head + wrapped(entry + wrapped(levels.map(nesting.payload(levels:)) ?? nesting.payload(size: room)))
  }
}

/// The ways to nest a value in CBOR.
private enum Nesting: CaseIterable {
  /// An array in an array.
  case arrays
  /// A map in a map, as the value of an empty key.
  case maps
  /// A map in a map, as the key. A payload has string keys only, but a reader reaches the innermost key first.
  case mapsAsKeys

  /// The bytes that begin one level.
  private var head: [UInt8] {
    switch self {
    case .arrays: [0x81]
    case .maps: [0xA1, 0x60]
    case .mapsAsKeys: [0xA1]
    }
  }

  /// Null inside this many levels.
  func payload(levels: Int) -> [UInt8] {
    var bytes = head
    while bytes.count < levels * head.count { bytes += bytes }
    return Array(bytes.prefix(levels * head.count)) + [0xF6]
  }

  /// The deepest payload of exactly this size. If the levels do not fill it, one array is added around them.
  func payload(size: Int) -> [UInt8] {
    let payload = payload(levels: (size - 1) / head.count)
    return payload.count == size ? payload : [0x81] + payload
  }

  /// The value that `payload` packs, for arrays and maps.
  func value(levels: Int) -> Any {
    var value: Any = NSNull()
    for _ in 0 ..< levels { value = self == .arrays ? [value] as Any : ["": value] as Any }
    return value
  }
}

private func bigEndian(_ number: Int) -> [UInt8] {
  [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: number >> $0) }
}

private func text(_ id: String) -> [UInt8] {
  [0x60 | UInt8(id.utf8.count)] + id.utf8
}

/// The bytes as a CBOR byte string.
private func wrapped(_ bytes: [UInt8]) -> [UInt8] {
  [0x5A] + bigEndian(bytes.count) + bytes
}
