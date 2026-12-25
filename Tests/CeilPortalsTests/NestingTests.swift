// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import XCTest

/// Tests of values that are nested as deep as a frame allows. A value can be nested as many levels deep as the
/// `maxDepth` of a core: 64 by default, and at most 512. A deeper one is not converted, in either direction, so the
/// other side cannot use up the stack.
@MainActor final class NestingTests: XCTestCase {
  /// The size of the largest frame that an ether of this package passes to a core: the body of an HTTP response.
  private let largestFrame = 1_048_576
  /// The default `maxDepth`, two others, and the lowest and the highest one.
  private let depths = [64, 4, 256, 1, 512]

  func testAPayloadIsReadMaxDepthLevelsDeepAndADeeperOneThrowsFailed() throws {
    for depth in depths {
      for nesting in Nesting.allCases {
        let atLimit = nesting.payload(levels: depth)
        if nesting != .mapsAsKeys {
          XCTAssertEqual(try pack(unpack(atLimit, maxDepth: depth), maxDepth: depth), atLimit, "\(nesting), \(depth)")
        }
        for payload in [nesting.payload(levels: depth + 1), nesting.payload(size: largestFrame)] {
          XCTAssertThrowsError(try unpack(payload, maxDepth: depth), "\(nesting), \(payload.count) bytes, \(depth)") {
            XCTAssertEqual("\($0)", "failed: the payload cannot be read")
          }
        }
      }
    }
  }

  /// A byte string is read as an array of its bytes, so it is one more level.
  func testAByteStringIsReadInsideOneArrayLessThanMaxDepthAndNotInsideMaxDepthArrays() throws {
    for depth in depths {
      let arrays = Nesting.arrays.payload(levels: depth - 1).dropLast(), bytes: [UInt8] = [0x41, 7]
      XCTAssertEqual(try pack(unpack(arrays + bytes, maxDepth: depth), maxDepth: depth), arrays + [0x81, 7])
      XCTAssertThrowsError(try unpack([0x81] + arrays + bytes, maxDepth: depth), "\(depth)") {
        XCTAssertEqual("\($0)", "failed: the payload cannot be read")
      }
    }
  }

  func testAValueIsPackedMaxDepthLevelsDeepAndADeeperOneThrowsFailed() throws {
    for depth in depths {
      for nesting in [Nesting.arrays, .maps] {
        let packed = try pack(nesting.value(levels: depth), maxDepth: depth)
        XCTAssertEqual(packed, nesting.payload(levels: depth), "\(nesting), \(depth)")
        for levels in [depth + 1, 1_000] {
          XCTAssertThrowsError(try pack(nesting.value(levels: levels), maxDepth: depth), "\(nesting), \(levels)") {
            XCTAssertEqual("\($0)", "failed: a value nested deeper than \(depth) levels cannot be sent")
          }
        }
      }
    }
  }

  /// Only the release of a value uses the stack for each level, not reading or packing it. The stack of the main thread
  /// of an iPhone is 1 MB.
  func testAValueOf512LevelsIsReadPackedAndReleasedInHalfTheStackOfAnIPhonesMainThread() throws {
    for nesting in [Nesting.arrays, .maps] {
      let payload = nesting.payload(levels: 512)
      var packed: [UInt8]?
      let used = try stackUsed {
        var value = try? unpack(payload, maxDepth: 512)
        packed = value.flatMap { try? pack($0, maxDepth: 512) }
        value = nil
      }
      XCTAssertEqual(packed, payload, "\(nesting)")
      XCTAssertLessThan(used, 512 * 1_024, "\(nesting)")
    }
  }

  /// The JSON packager converts a value that any core can read: its limit is the highest `maxDepth`. A deeper payload
  /// becomes the byte FF, which is not a value. Text nested deeper than 1,024 levels is not read at all. The payload is
  /// inside 3 levels of the frame.
  func testTheJsonPackagerConvertsAPayload512LevelsDeepAndNoDeeperOne() throws {
    for (open, close) in [("[", "]"), (#"{"":"#, "}")] {
      func text(_ levels: Int) -> String {
        let payload = String(repeating: open, count: levels) + "null" + String(repeating: close, count: levels)
        return #"{"from":"a1","to":"sensor","sync":5,"queue":[{"index":2,"call":"echo","payload":\#(payload)}]}"#
      }
      let atLimit = try XCTUnwrap(JsonPackager.unpack(text(512)))
      XCTAssertEqual(JsonPackager.pack(atLimit), text(512))
      for levels in [513, 1_021] {
        let frame = try XCTUnwrap(JsonPackager.unpack(text(levels)), "a frame with a payload that cannot be read")
        XCTAssertEqual(frame.suffix(2), [0x41, 0xFF], "\(levels) levels")
        XCTAssertNil(JsonPackager.pack(frame), "\(levels) levels")
      }
      for levels in [1_022, (largestFrame - text(0).count) / (open.count + close.count)] {
        XCTAssertNil(JsonPackager.unpack(text(levels)), "\(levels) levels")
      }
    }
    for nesting in Nesting.allCases {
      let frame = frame(calling: nesting, levels: nil, index: 2, sync: 5)
      XCTAssertEqual(frame.count, largestFrame)
      XCTAssertNil(JsonPackager.pack(frame), "\(nesting)")
    }
  }

  /// The action returns its payload, so the payload is read and packed again. The next call has a payload of 64 levels.
  func testACallWithTheDeepestPayloadThatFitsGetsFailedAndTheNextCallGetsItsReply() async throws {
    for core in [PortalsCore(), PortalsCore(maxDepth: 512)] {
      let medium = PeerMedium(), visitor = Peer(on: medium)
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
        let next = try await echo(.arrays, levels: 64)
        XCTAssertEqual(Array(next.suffix(65)), Nesting.arrays.payload(levels: 64), "after \(nesting)")
      }
      core.unexpose("sensor")
    }
  }

  func testACallWhoseReplyHasTheDeepestPayloadThatFitsThrowsFailedAndTheConnectionStaysOpen() async throws {
    for core in [PortalsCore(), PortalsCore(maxDepth: 512)] {
      let host = Peer(on: PeerMedium())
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
  }

  /// The two cores have the same `maxDepth`. The action `echo` returns its payload, and `read` a value that is nested
  /// as deep as its payload states. A value that is too deep is not sent, so it fails at the side that would send it: at
  /// the caller for a payload, and at the host for a result.
  func testTwoCoresSendValuesOfMaxDepthLevelsInBothDirectionsAndNoDeeperOnes() async throws {
    for depth in depths {
      let medium = LocalMedium(), home = PortalsCore(maxDepth: depth), away = PortalsCore(maxDepth: depth)
      var echoes = 0
      let echo: Action = { payload, _ in
        echoes += 1
        return payload
      }
      try home.expose("sensor", over: medium, allow: .everyone, actions: ["echo": echo, "read": read])
      for ether in [medium.ether(), TextEther(medium.ether())] as [any PortalsEther] {
        let sensor = try await away.open("sensor", over: ether)
        for nesting in [Nesting.arrays, .maps] {
          let result = try await sensor.call("echo", nesting.value(levels: depth), timeout: .seconds(5))
          let packed = try pack(XCTUnwrap(result), maxDepth: depth)
          XCTAssertEqual(packed, nesting.payload(levels: depth), "\(nesting), \(depth), \(ether)")
        }
        let payload = await outcome { try await sensor.call("echo", Nesting.arrays.value(levels: depth + 1)) }
        let result = await outcome { try await sensor.call("read", depth + 1, timeout: .seconds(5)) }
        let tooDeep = "failed: a value nested deeper than \(depth) levels cannot be sent"
        XCTAssertEqual([payload, result], [tooDeep, tooDeep], "\(ether)")
        XCTAssertNil(sensor.endReason)
        sensor.close()
      }
      XCTAssertEqual(echoes, 4, "\(depth)")
      home.unexpose("sensor")
    }
  }

  /// The visitor calls `echo` and `read` of the host, and the host calls `echo` of the visitor. A value that is one
  /// level too deep for one side arrives there, and that call fails. The next call, with a value that is not too deep,
  /// gets its result.
  func testTheSideWithTheLowerMaxDepthFailsTheCallAndTheConnectionStaysOpen() async throws {
    for (host, visitor) in [(4, 256), (256, 4), (64, 512), (512, 64)] {
      let lower = min(host, visitor), medium = LocalMedium()
      let home = PortalsCore(maxDepth: host), away = PortalsCore(maxDepth: visitor)
      var visits: [Visitor] = [], ran: [String] = []
      let echo: Action = { payload, _ in
        ran.append("host")
        return payload
      }
      let echoOfVisitor: VisitorAction = { payload in
        ran.append("visitor")
        return payload
      }
      try home.expose(
        "sensor", over: medium, allow: .everyone, actions: ["echo": echo, "read": read],
        onOpen: { visits.append($0) })
      for ether in [medium.ether(), TextEther(medium.ether())] as [any PortalsEther] {
        let sensor = try await away.open("sensor", over: ether, actions: ["echo": echoOfVisitor])
        await until { visits.last.map { $0.endReason == nil } == true }
        let visit = try XCTUnwrap(visits.last)
        ran = []
        for levels in [lower + 1, lower] {
          let value = Nesting.maps.value(levels: levels)
          let call: () async throws -> Any? =
            host < visitor
            ? { try await sensor.call("echo", value, timeout: .seconds(5)) }
            : { try await visit.call("echo", value, timeout: .seconds(5)) }
          let echoed = await outcome(call)
          let expected = levels > lower ? "failed: the payload cannot be read" : json(value)
          XCTAssertEqual(echoed, expected, "\(levels) levels, \(host) and \(visitor), \(ether)")
        }
        XCTAssertEqual(ran, [host < visitor ? "host" : "visitor"], "the action runs only with the value that is read")
        if visitor < host {
          let tooDeep = await outcome { try await sensor.call("read", lower + 1, timeout: .seconds(5)) }
          let next = await outcome { try await sensor.call("read", lower, timeout: .seconds(5)) }
          XCTAssertEqual(tooDeep, "failed: the payload cannot be read", "\(ether)")
          XCTAssertEqual(next, json(Nesting.arrays.value(levels: lower)), "\(ether)")
        }
        XCTAssertNil(sensor.endReason)
        XCTAssertNil(visit.endReason)
        sensor.close()
        await until { visit.endReason != nil }
      }
      home.unexpose("sensor")
    }
  }

  /// The core makes the description of what a visitor provides, which is nested 3 levels deep.
  func testAVisitorWithAMaxDepthOf1DescribesItsActions() async throws {
    let medium = LocalMedium(), home = PortalsCore(), away = PortalsCore(maxDepth: 1)
    var visit: Visitor?
    try home.expose("sensor", over: medium, allow: .everyone, onOpen: { visit = $0 })
    let sensor = try await away.open(
      "sensor", over: medium.ether(), description: "alice's phone", actions: ["ring": { _ in nil }])
    await until { visit != nil }
    let described = await outcome { try await visit?.call("@describe", timeout: .seconds(5)) }
    XCTAssertEqual(described, #"{"actions":{"ring":{}},"description":"alice's phone"}"#)
    sensor.close()
    home.unexpose("sensor")
  }

  /// An action that returns arrays, nested as deep as its payload states.
  private let read: Action = { levels, _ in Nesting.arrays.value(levels: levels as? Int ?? 0) }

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

/// An ether that carries the frames of another ether as JSON text, in both directions.
@MainActor private final class TextEther: PortalsEther {
  private let under: any PortalsEther

  init(_ under: any PortalsEther) {
    self.under = under
  }

  func attach(
    receive: @escaping @MainActor @Sendable ([UInt8]) -> Void, ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws {
    try under.attach(receive: { JsonPackager.pack($0).flatMap(JsonPackager.unpack).map(receive) }, ended: ended)
  }

  func send(_ frame: [UInt8]) {
    JsonPackager.pack(frame).flatMap(JsonPackager.unpack).map(under.send)
  }

  func detach() {
    under.detach()
  }
}

/// Runs a function on a separate thread, and returns how many bytes of the thread's stack it used. Every byte of the
/// stack has the same value before the function runs, and those that have another one afterwards were used.
private func stackUsed(by function: @escaping () -> Void) throws -> Int {
  final class Function {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
  }
  let size = 8 << 20, stack = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 1 << 14)
  defer { stack.deallocate() }
  memset(stack, 0xA5, size)
  var attributes = pthread_attr_t(), thread: pthread_t?
  pthread_attr_init(&attributes)
  defer { pthread_attr_destroy(&attributes) }
  let isSet = pthread_attr_setstack(&attributes, stack, size), context = Unmanaged.passRetained(Function(function))
  let isCreated = pthread_create(
    &thread, &attributes,
    { context in
      Unmanaged<Function>.fromOpaque(context).takeRetainedValue().run()
      return nil
    }, context.toOpaque())
  guard isSet == 0, isCreated == 0, let thread else { throw PortalError(code: "failed", message: "no thread") }
  pthread_join(thread, nil)
  return size - UnsafeRawBufferPointer(start: stack, count: size).prefix { $0 == 0xA5 }.count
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
