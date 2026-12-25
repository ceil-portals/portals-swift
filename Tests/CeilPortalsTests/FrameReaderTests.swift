// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import CeilPortalsBle
import Foundation
import XCTest

/// Fuzz tests of the code that reads what arrives: frames as JSON text, payloads, Bluetooth LE packets, and frames that
/// arrive at a core. Each test passes mutated test cases (see `Mutations.swift`) to one reader, and compares the result
/// with what the rules require, which it determines without that reader.
@MainActor final class FrameReaderTests: XCTestCase {
  /// `JsonPackager.unpack` returns a frame exactly when the text is one by rules 13 and 20, and the frame is of another
  /// version exactly when the text is. Foundation reads the text to decide that. Three kinds of text are not compared,
  /// because Foundation reads them differently: it uses the first value of a key that appears twice, it accepts a comma
  /// after the last member of an object or an array, and it rejects a text with a number too large for a 64-bit float,
  /// which is a frame for the packager.
  func testATextUnpacksExactlyWhenItIsAFrameAndTheResultIsAFrame() throws {
    let cases = try Cases().texts, notCompared = #""(from|to|queue|error)".*"\1"|,\s*[}\]]|\d[eE][+-]?\d{3}"#
    var generator = Generator(seed: 1), frames = 0, digest = Digest()
    for number in 1 ... fuzzInputs {
      let text = String(decoding: generator.mutated(cases), as: UTF8.self), frame = JsonPackager.unpack(text)
      if let frame {
        frames += 1
        digest.add(frame)
        // nil if a part or a payload of the frame cannot be read, or if the frame is of another version
        let packed = JsonPackager.pack(frame)
        guard meaning(of: frame) != .noFrame, packed.flatMap(JsonPackager.unpack).flatMap(JsonPackager.pack) == packed
        else { return XCTFail("input \(number) unpacks to \(hex(frame)): \(text.debugDescription)") }
      }
      if frame.flatMap(isOfAnotherVersion) != isOfAnotherVersion(text),
        text.range(of: notCompared, options: .regularExpression) == nil
      {
        let result = frame.map { "unpacks to \(hex($0))" } ?? "does not unpack"
        return XCTFail("input \(number) \(result): \(text.debugDescription)")
      }
    }
    print("texts: \(fuzzInputs) inputs, \(frames) unpacked, digest \(digest)")
  }

  /// The bytes of a payload are read as the value that they hold, and that value is packed as bytes that hold it. If
  /// they hold no value that a payload can have, reading them throws `failed`. `Items` reads the same bytes without the
  /// library. The first inputs are the cases without mutations.
  func testAPayloadIsReadAsTheValueThatItsBytesHoldAndPackedAsTheSameValue() throws {
    let cases = try Cases().payloads
    var generator = Generator(seed: 2), values = 0, digest = Digest()
    for number in 1 ... fuzzInputs {
      let payload = number <= cases.count ? cases[number - 1].bytes : generator.mutated(cases)
      var items = Items(rest: payload[...])
      let expected = items.value()
      do {
        let value = try unpack(payload, maxDepth: 64), packed = try pack(value, maxDepth: 64)
        var packedItems = Items(rest: packed[...])
        guard text(of: value) == expected, packedItems.value() == expected else {
          let problem = "is read as \(text(of: value)) and packed as \(hex(packed)), not \(expected ?? "rejected")"
          return XCTFail("input \(number) \(problem): \(hex(payload))")
        }
        values += 1
        digest.add(packed)
      } catch {
        guard "\(error)" == "failed: the payload cannot be read", expected == nil else {
          return XCTFail("input \(number) throws \(error), and holds \(expected ?? "no value"): \(hex(payload))")
        }
      }
    }
    print("payloads: \(fuzzInputs) inputs, \(values) read, digest \(digest)")
  }

  /// The library, and `Items`, read each kind of value as it is written here, and reject what is no value of a payload.
  func testEachKindOfValueIsReadAsWrittenHere() {
    let values: [(bytes: [UInt8], text: String?)] = [
      ([0xF4], "false"), ([0xF5], "true"), ([0xF6], "null"), ([0xF7], nil),
      ([0], "0"), ([0x17], "23"), ([0x18, 0xFF], "255"), ([0x19, 1, 0], "256"), ([0x1A, 1, 0, 0, 0], "16777216"),
      ([0x1B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], "18446744073709551615"), ([0x1C], nil), ([0x18], nil),
      ([0x20], "-1"), ([0x39, 1, 0], "-257"), ([0x3B, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], "\(Int.min)"),
      ([0xFA, 0x3F, 0xC0, 0, 0], "1.5"), ([0xFB, 0xC0, 0x04, 0, 0, 0, 0, 0, 0], "-2.5"),
      ([0x62, 0x61, 0x62], #""ab""#), ([0x62, 0x61], nil), ([0x43, 1, 2, 3], "[1,2,3]"),
      ([0x82, 0xF4, 0x80], "[false,[]]"), ([0x82, 0xF4], nil),
      ([0xA2, 0x61, 0x62, 1, 0x61, 0x61, 0xF5], #"{"a":true,"b":1}"#), ([0xA1, 1, 2], nil), ([0xC1, 1], nil),
    ]
    for (bytes, expected) in values {
      var items = Items(rest: bytes[...])
      XCTAssertEqual((try? unpack(bytes, maxDepth: 64)).map(text(of:)), expected, hex(bytes))
      XCTAssertEqual(items.value(), expected, hex(bytes))
    }
  }

  /// A joiner returns a frame exactly when the newest packets are at the positions 0, 1, 2 and so on, only the last of
  /// them is marked as the last, each holds at least one byte of the frame, and the frame is not longer than the
  /// capacity. The packets are those of the paradigm's frames: one in eight is mutated, one in sixteen is lost, and one
  /// in sixteen arrives twice.
  func testPacketsJoinExactlyWhenTheyAreCompleteAndInOrder() throws {
    let cases = try Cases().frames, capacity = 64
    var generator = Generator(seed: 3), joined = BleJoined(capacity: capacity), arrived: [[UInt8]] = []
    var frames = 0, digest = Digest()
    while arrived.count < fuzzInputs {
      let room = Int.random(in: 2 ... 40, using: &generator)
      let cut = BlePackets.cut(cases.randomElement(using: &generator)!.bytes, room: room)
      let packets = cut.flatMap { packet -> [[UInt8]] in
        switch Int.random(in: 0 ..< 16, using: &generator) {
        case 0, 1: [generator.mutated([Case(bytes: packet, fields: [0])])]
        case 2: []
        case 3: [packet, packet]
        default: [packet]
        }
      }
      for packet in packets {
        arrived.append(packet)
        let last = packet.first ?? 0, run = arrived.suffix(Int(last & 0x7F) + 1)
        let isComplete = last & 0x80 != 0 && run.count == Int(last & 0x7F) + 1
          && run.enumerated().allSatisfy { position, packet in
            packet.count > 1 && packet[0] == UInt8(position) | (position == run.count - 1 ? 0x80 : 0)
          }
        let whole = run.flatMap { $0.dropFirst() }, frame = joined.take(packet)
        guard frame == (isComplete && whole.count <= capacity ? whole : nil) else {
          let packets = arrived.suffix(129).map(hex)
          return XCTFail("packet \(arrived.count) returns \(frame.map(hex) ?? "no frame"): \(packets)")
        }
        guard let frame else { continue }
        frames += 1
        digest.add(frame)
      }
    }
    print("packets: \(arrived.count) inputs, \(frames) frames joined, digest \(digest)")
  }

  /// The test cases without mutations: the ones in bytes, from both of the paradigm's files, and the invalid frames,
  /// which are JSON text. A text that does not unpack arrives as an empty frame, which gets no response.
  func testACoreReadsEachTestCaseOfTheParadigmAsItsGroupStates() async throws {
    let cases = try Cases(), medium = PeerMedium(), core = PortalsCore()
    XCTAssertEqual(cases.lines.map(\.name), cases.frames.map(\.name), "the two files differ in their test cases")
    for name in exposedNames { try core.expose(name, over: medium, allow: .everyone) }
    for example in cases.frames + cases.lines {
      // The groups that are missing here, `dropped` and `drop`, contain no frames.
      let expected = ["valid": false, "another": true, "other": true][example.group]
      XCTAssertEqual(isOfAnotherVersion(example.bytes), expected, "\(example.group): \(example.name)")
      let problem = await problem(delivering: example.bytes, from: Peer(on: medium))
      XCTAssertNil(problem, "\(example.group): \(example.name)")
    }
    var otherVersions = 0
    for example in cases.texts where example.group == "invalid" {
      let text = String(decoding: example.bytes, as: UTF8.self), frame = JsonPackager.unpack(text) ?? []
      if case .first = meaning(of: frame) { XCTFail("begins a connection: \(example.name)") }
      XCTAssertEqual(isOfAnotherVersion(frame), isOfAnotherVersion(text), example.name)
      if isOfAnotherVersion(text) == true { otherVersions += 1 }
      let problem = await problem(delivering: frame, from: Peer(on: medium))
      XCTAssertNil(problem, example.name)
    }
    XCTAssertGreaterThan(otherVersions, 0)
    for name in exposedNames { core.unexpose(name) }
  }

  /// A core that knows no connection begins one exactly when the first frame of a connection arrives, and responds to
  /// everything else as the rules require (see `Meaning`). Each input arrives from a separate peer, at one core.
  func testAnArrivingFrameBeginsAConnectionExactlyWhenItIsAFirstFrame() async throws {
    let cases = try Cases().frames, medium = PeerMedium(), core = PortalsCore()
    for name in exposedNames { try core.expose(name, over: medium, allow: .everyone) }
    var generator = Generator(seed: 4), digest = Digest(), last = Peer(on: medium)
    var connections = 0, otherVersions = 0
    coreNumbers = Generator(seed: 5)
    defer { coreNumbers = nil }
    for number in 1 ... fuzzInputs {
      let frame = generator.mutated(cases), peer = Peer(on: medium), meaning = meaning(of: frame)
      if let problem = await problem(delivering: frame, from: peer) {
        return XCTFail("input \(number) \(problem): \(hex(frame))")
      }
      guard !last.isAttached else { return XCTFail("before input \(number), an ether with no connection is attached") }
      peer.sent.forEach { digest.add($0) }
      if case .first = meaning { connections += 1 }
      if case .anotherVersion = meaning { otherVersions += 1 }
      last = peer
    }
    let visitor = Peer(on: medium)
    await visitor.deliver(visitor.enterFrame("sensor", id: "alice"))
    XCTAssertTrue(visitor.isAttached, "the core accepts no visitor after the inputs")
    XCTAssertNotEqual(coreNumbers?.state, 5, "the core does not use the random numbers of the test")
    for name in exposedNames { core.unexpose(name) }
    print(
      "frames: \(fuzzInputs) inputs, \(connections) connections began, \(otherVersions) of another version, "
        + "digest \(digest)")
  }

  /// `[0, "!", "~", 0, [<[] 1, "@enter">]]`: the list of the entry is empty, and its items follow outside it. The core
  /// must respond with `[3, "~", "!", 4]`, the ended frame with `gone`.
  func testAnEntryWhoseListEndsBeforeItsItemsBeginsNoConnection() async throws {
    let frame: [UInt8] = [0x85, 0, 0x61, 0x21, 0x61, 0x7E, 0, 0x81, 0x49, 0x80, 1, 0x66] + Array("@enter".utf8)
    let sent = try await response(to: frame)
    XCTAssertEqual(sent, [[0x84, 3, 0x61, 0x7E, 0x61, 0x21, 4]])
  }

  /// `[0, "!", "~", sync, [<[2] "read">]]`: the list of the entry holds its index, and the name follows outside it. The
  /// core must end the connection with `[3, "~", "!", 3]`, the ended frame with `failed` (rule 15), and run nothing.
  func testACallWhoseListEndsBeforeItsNameEndsTheConnection() async throws {
    let medium = PeerMedium(), core = PortalsCore(), peer = Peer(on: medium)
    var runs = 0
    let read: Action = { _, _ in
      runs += 1
      return 21
    }
    try core.expose("~", over: medium, allow: .everyone, actions: ["read": read])
    await peer.deliver(peer.enterFrame("~", id: "!"))
    let acknowledge = try XCTUnwrap(peer.nextFrame())  // its last byte is the head of the empty queue
    await peer.deliver(acknowledge.dropLast() + [0x81, 0x47, 0x81, 2, 0x64] + Array("read".utf8))
    await Task.yield()
    XCTAssertEqual(peer.sent.last, [0x84, 3, 0x61, 0x7E, 0x61, 0x21, 3])
    XCTAssertEqual(runs, 0)
    core.unexpose("~")
  }

  /// `[0, "!", "~", 0, [` and nothing more: the queue states one entry, and the frame ends before it. The core must
  /// respond with `[3, "~", "!", 4]`, the ended frame with `gone`.
  func testAFrameThatEndsBeforeItsFirstEntryIsRespondedToWithGone() async throws {
    let frame: [UInt8] = [0x85, 0, 0x61, 0x21, 0x61, 0x7E, 0, 0x81]
    let sent = try await response(to: frame)
    XCTAssertEqual(sent, [[0x84, 3, 0x61, 0x7E, 0x61, 0x21, 4]])
  }

  /// Returns the frames that a core that exposes `~` sends when a frame arrives and the name is then unexposed.
  private func response(to frame: [UInt8]) async throws -> [[UInt8]] {
    let medium = PeerMedium(), core = PortalsCore(), peer = Peer(on: medium)
    try core.expose("~", over: medium, allow: .everyone)
    await peer.deliver(frame)
    core.unexpose("~")
    return peer.sent
  }

  /// Delivers a frame from a peer that the core has no connection with, and ends the connection that the frame begins,
  /// if any.
  ///
  /// - Returns: What the core did against the rules, or nil if it followed them.
  private func problem(delivering frame: [UInt8], from peer: Peer) async -> String? {
    await peer.deliver(frame)
    let sent = peer.sent
    switch meaning(of: frame) {
    case .first(let from, let to):
      // [0, to, from, 1, [<the reply>]]
      guard sent.count == 1, sent[0].starts(with: [0x85, 0] + text(to) + text(from) + [1, 0x81]), peer.isAttached
      else { return "begins no connection, and gets \(sent.map(hex))" }
      await peer.deliver([0x84, 3] + text(from) + text(to) + [4])  // the ended frame, which gets no response
      return peer.sent.count == 1 ? nil : "gets a response to the ended frame"
    case .unknownConnection(let from, let to):
      let gone = [0x84, 3] + text(to) + text(from) + [4]  // [3, to, from, 4]
      return sent == [gone] && !peer.isAttached ? nil : "gets \(sent.map(hex)), not gone"
    case .anotherVersion(let from, let to) where isExposed(to):
      let failed = [0x84, 3] + text(to) + text(from) + [3]  // [3, to, from, 3]
      return sent == [failed] && !peer.isAttached ? nil : "gets \(sent.map(hex)), not failed"
    case .noFrame, .ended, .anotherVersion:
      return sent.isEmpty && !peer.isAttached ? nil : "gets \(sent.map(hex)), not nothing"
    }
  }
}

/// The names that the core under test exposes: the hosts of the paradigm's test cases.
private let exposedNames = ["sensor", "~"]

private func isExposed(_ id: [UInt8]) -> Bool {
  exposedNames.contains { Array($0.utf8) == id }
}

/// What a frame is to a core that exposes `exposedNames`, allows everyone, and does not know the frame's connection.
private enum Meaning: Equatable {
  /// Not a frame. The core drops it (rule 13).
  case noFrame
  /// A frame of another version. The core responds with the ended frame and `failed` if the frame is addressed to a
  /// name that it exposes, and does not respond in any other case (rule 20).
  case anotherVersion(from: [UInt8], to: [UInt8])
  /// The ended frame. The core does not respond to it (rule 10).
  case ended
  /// The first frame of a connection. The core begins the connection, and replies to `@enter` (rule 3).
  case first(from: [UInt8], to: [UInt8])
  /// Any other frame. The core responds with the ended frame and `gone` (rule 11).
  case unknownConnection(from: [UInt8], to: [UInt8])
}

private func meaning(of bytes: [UInt8]) -> Meaning {
  var frame = Items(rest: bytes[...])
  guard let items = frame.number(4), items >= 3, let kind = frame.number(0), let from = frame.string(3),
    let to = frame.string(3), isId(from), isId(to)
  else { return .noFrame }
  guard kind == 0 || kind == 3 else { return .anotherVersion(from: from, to: to) }
  guard kind == 0 else { return .ended }
  guard isExposed(to), items >= 5, frame.number(0) == 0, let count = frame.number(4), count >= 1,
    let first = frame.string(2)
  else { return .unknownConnection(from: from, to: to) }
  var entry = Items(rest: first[...])
  guard let items = entry.number(4), items >= 2, entry.number(0) == 1, entry.string(3) == Array("@enter".utf8)
  else { return .unknownConnection(from: from, to: to) }
  return .first(from: from, to: to)
}

/// Reads CBOR items one after another, without the library. Each function returns nil if the next item cannot be read.
private struct Items {
  var rest: ArraySlice<UInt8>

  /// The head of the next item: its major type, the low five bits of its first byte, and its number, which is in those
  /// bits or in the 1, 2, 4 or 8 bytes after them.
  private mutating func head() -> (type: UInt8, info: UInt8, number: UInt64)? {
    guard let first = rest.popFirst(), first & 31 < 28 else { return nil }
    let info = first & 31, size = info < 24 ? 0 : 1 << Int(info - 24)
    guard let bytes = bytes(size) else { return nil }
    return (first >> 5, info, size == 0 ? UInt64(info) : bytes.reduce(0) { $0 << 8 | UInt64($1) })
  }

  private mutating func bytes(_ count: Int) -> [UInt8]? {
    guard count <= rest.count else { return nil }
    defer { rest = rest.dropFirst(count) }
    return Array(rest.prefix(count))
  }

  /// The number of the next item, which must be of the major type `type`: an unsigned integer, or the length or count
  /// of a string or a list. As in a frame, it is written in at most 5 bytes.
  mutating func number(_ type: UInt8) -> Int? {
    guard let head = head(), head.type == type, head.info < 27 else { return nil }
    return Int(head.number)
  }

  /// The bytes of the next item, which must be a byte string (2) or a text string (3).
  mutating func string(_ type: UInt8) -> [UInt8]? {
    number(type).flatMap { bytes($0) }
  }

  /// The value of the next item in the form of `text(of:)`, or nil if a payload cannot hold it.
  ///
  /// - Parameter levels: How many levels of arrays and maps the item can have. A byte string is an array of its bytes.
  mutating func value(levels: Int = 64) -> String? {
    guard let head = head(), levels > 0 || ![2, 4, 5].contains(head.type) else { return nil }
    switch (head.type, head.info) {
    case (0, _): return "\(head.number)"
    case (1, _): return Int64(exactly: head.number).map { "\(-1 - $0)" } ?? text(of: -1 - Double(head.number))
    case (2, _), (3, _):
      guard let length = Int(exactly: head.number), let bytes = bytes(length) else { return nil }
      return text(of: head.type == 2 ? bytes.map { Int($0) } : String(decoding: bytes, as: UTF8.self))
    case (4, _):
      var items: [String] = []
      for _ in 0 ..< head.number {
        guard let item = value(levels: levels - 1) else { return nil }
        items.append(item)
      }
      return "[\(items.joined(separator: ","))]"
    case (5, _):
      var members: [String: String] = [:]
      for _ in 0 ..< head.number {
        let isText = rest.first.map { $0 >> 5 } == 3
        guard isText, let key = value(levels: 0), let member = value(levels: levels - 1) else { return nil }
        members[key] = member
      }
      return text(ofMembers: members)
    case (7, 20): return "false"
    case (7, 21): return "true"
    case (7, 22): return "null"
    case (7, 26): return text(of: Double(Float(bitPattern: UInt32(head.number))))
    case (7, 27): return text(of: Double(bitPattern: head.number))
    default: return nil
    }
  }
}

/// A value that a payload can hold, as text. A number has the same text in every type that holds it, and every NaN
/// has the same text, whatever its sign and its payload.
private func text(of value: Any) -> String {
  switch value {
  case is NSNull: "null"
  case let flag as Bool: flag ? "true" : "false"
  case let number as Int: "\(number)"
  case let number as UInt64: "\(number)"
  case let number as Double where number.isNaN: "nan"
  case let number as Double:
    Int64(exactly: number).map { "\($0)" } ?? UInt64(exactly: number).map { "\($0)" } ?? "\(number)"
  case let text as String: text.debugDescription
  case let array as [Any]: "[\(array.map(text(of:)).joined(separator: ","))]"
  case let map as [String: Any]:
    text(ofMembers: Dictionary(uniqueKeysWithValues: map.map { ($0.key.debugDescription, text(of: $0.value)) }))
  default: "a value of type \(type(of: value))"
  }
}

/// A map as text, from its keys and values as text. The keys are sorted.
private func text(ofMembers members: [String: String]) -> String {
  "{\(members.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ","))}"
}

/// Whether the frame is of another version (rule 20), or nil if the bytes are not a frame (rule 13).
private func isOfAnotherVersion(_ bytes: [UInt8]) -> Bool? {
  switch meaning(of: bytes) {
  case .noFrame: nil
  case .anotherVersion: true
  default: false
  }
}

/// Whether the frame is of another version (rule 20), or nil if the text is not a frame (rule 13). Foundation reads the
/// text.
private func isOfAnotherVersion(_ text: String) -> Bool? {
  let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
  guard let frame = object as? [String: Any], let from = frame["from"] as? String, let to = frame["to"] as? String,
    isId(Array(from.utf8)), isId(Array(to.utf8))
  else { return nil }
  if frame["v"] != nil { return true }
  return (frame["queue"] == nil) != (frame["error"] == nil) ? false : nil
}

private func isId(_ id: [UInt8]) -> Bool {
  (1 ... 36).contains(id.count) && id.allSatisfy { (0x21 ... 0x7E).contains($0) }
}

/// An id as a CBOR text string.
private func text(_ id: [UInt8]) -> [UInt8] {
  (id.count < 24 ? [0x60 | UInt8(id.count)] : [0x78, UInt8(id.count)]) + id
}

private func hex(_ bytes: [UInt8]) -> String {
  bytes.map { String(format: "%02x", $0) }.joined()
}
