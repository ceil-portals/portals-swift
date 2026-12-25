// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortals
import Foundation
import XCTest

/// Tests of the HTTP ether against a portal that runs inside the test process (`HttpPortal`), so no request leaves the
/// process. When the ether has no running task, it sends no further request.
@MainActor final class HttpEtherTests: XCTestCase {
  func testEnteringDescribingCallingAnErrorAndLeavingWithTheEndedFrameSentOnce() async throws {
    let portal = HttpPortal()
    var gone: [String] = []
    try portal.core.expose(
      "sensor", over: portal.medium, description: "a sensor", allow: .everyone,
      actions: [
        "echo": { payload, _ in payload },
        "rename": { _, _ in throw PortalError(code: "denied", message: "not yours") },
      ],
      onClose: { _, why in gone.append("\(why)") })
    let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    let described = await outcome { try await sensor.call("@describe") }
    let echo = await outcome { try await sensor.call("echo", ["celsius": 21, "where": "kitchen"]) }
    let rename = await outcome { try await sensor.call("rename") }
    sensor.close()
    await until { !gone.isEmpty && ether.runningTasks == 0 }
    XCTAssertEqual(described, #"{"actions":{"echo":{},"rename":{}},"description":"a sensor","id":"sensor"}"#)
    XCTAssertEqual(echo, #"{"celsius":21,"where":"kitchen"}"#)
    XCTAssertEqual(rename, "denied: not yours")
    XCTAssertEqual(gone, ["gone: left"])
    XCTAssertEqual(portal.endedFrames, 1)
    XCTAssertEqual(portal.requests.last?.frame?["error"] as? [String: String], ["code": "gone", "message": "left"])
    XCTAssertTrue(
      portal.requests.allSatisfy {
        $0.url == portal.url && $0.method == "POST" && $0.contentType == "application/json" && $0.authorization == nil
      })
    XCTAssertEqual(portal.requestsInFlight, 0)
    portal.core.unexpose("sensor")
  }

  func testWithCborEnteringDescribingCallingAnErrorAndLeavingSendTheCoresBytesAsApplicationCbor() async throws {
    let portal = HttpPortal(format: .cbor)
    var gone: [String] = []
    try portal.core.expose(
      "sensor", over: portal.medium, description: "a sensor", allow: .everyone,
      actions: [
        "echo": { payload, _ in payload },
        "rename": { _, _ in throw PortalError(code: "denied", message: "not yours") },
      ],
      onClose: { _, why in gone.append("\(why)") })
    let away = PortalsCore(), ether = HttpEther(url: portal.url, format: .cbor, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    let described = await outcome { try await sensor.call("@describe") }
    let echo = await outcome { try await sensor.call("echo", ["celsius": 21, "where": "kitchen"]) }
    let rename = await outcome { try await sensor.call("rename") }
    sensor.close()
    await until { !gone.isEmpty && ether.runningTasks == 0 }
    XCTAssertEqual(described, #"{"actions":{"echo":{},"rename":{}},"description":"a sensor","id":"sensor"}"#)
    XCTAssertEqual(echo, #"{"celsius":21,"where":"kitchen"}"#)
    XCTAssertEqual(rename, "denied: not yours")
    XCTAssertEqual(gone, ["gone: left"])
    XCTAssertEqual(portal.endedFrames, 1)
    XCTAssertEqual(portal.requests.last?.frame?["error"] as? [String: String], ["code": "gone", "message": "left"])
    // Every body is a frame in the core's bytes, and none is JSON text.
    XCTAssertTrue(
      portal.requests.allSatisfy {
        $0.contentType == "application/cbor" && $0.frame != nil
          && (try? JSONSerialization.jsonObject(with: $0.body, options: .fragmentsAllowed)) == nil
      })
    XCTAssertEqual(portal.requestsInFlight, 0)
    portal.core.unexpose("sensor")
  }

  func testARedirectIsNotFollowedAndTheTokenIsNotSentToItsTarget() async throws {
    let portal = HttpPortal()
    portal.statuses = [307]
    try portal.core.expose("sensor", over: portal.medium, allow: .everyone)
    let away = PortalsCore(), ether = HttpEther(url: portal.url, token: { "secret" }, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    sensor.close()
    await until { ether.runningTasks == 0 }
    XCTAssertEqual(portal.requests.first?.response, "")
    XCTAssertEqual(portal.requests.first?.text, portal.requests.dropFirst().first?.text)  // resent after it failed
    XCTAssertTrue(portal.requests.allSatisfy { $0.url == portal.url && $0.authorization == "Bearer secret" })
    XCTAssertEqual(portal.requestsInFlight, 0)
    portal.core.unexpose("sensor")
  }

  func testAHostThatOnlyAcknowledgesACallSendsItsReplyInALaterResponse() async throws {
    let portal = HttpPortal()
    var reading: CheckedContinuation<Void, Never>?
    try portal.core.expose(
      "sensor", over: portal.medium, allow: .everyone,
      actions: [
        "read": { _, _ in
          await withCheckedContinuation { reading = $0 }
          return ["celsius": 21]
        }
      ])
    let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    var read: String?
    Task { read = await outcome { try await sensor.call("read") } }
    await until { reading != nil }
    let call = portal.requests.firstIndex { $0.text.contains(#""call":"read""#) }
    reading?.resume()
    await until { read != nil }
    let reply = portal.requests.firstIndex { $0.response?.contains(#""payload":{"celsius":21}"#) == true }
    sensor.close()
    await until { ether.runningTasks == 0 }
    XCTAssertEqual(read, #"{"celsius":21}"#)
    XCTAssertEqual(call.flatMap { portal.requests[$0].response?.hasSuffix(#""queue":[]}"#) }, true)
    XCTAssertGreaterThan(reply ?? 0, call ?? .max)
    portal.core.unexpose("sensor")
  }

  func testAHeldRequestGetsItsResponseLaterAndAnEndedFrameInItStopsThePolling() async throws {
    let portal = HttpPortal()
    portal.heldNames = ["sensor"]
    var visitor: Visitor?
    try portal.core.expose("sensor", over: portal.medium, allow: .everyone, onOpen: { visitor = $0 })
    let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
    var told: [String] = []
    _ = try await away.open("sensor", over: ether, onClose: { told.append("\($0)") })
    await until { portal.heldRequests == 1 }
    let requestsBefore = portal.requests.count
    visitor?.close()
    await until { !told.isEmpty && ether.runningTasks == 0 }
    XCTAssertEqual(told, ["gone: left"])
    XCTAssertEqual(portal.requests.count, requestsBefore)
    XCTAssertEqual(portal.requestsInFlight, 0)
    portal.core.unexpose("sensor")
  }

  func testAPortalThatRejectsTheClientEndsTheEtherWithTheStatusAndNoRequestFollows() async throws {
    for status in [401, 403, 404, 415] {
      let portal = HttpPortal()
      portal.statuses = [status]
      try portal.core.expose("sensor", over: portal.medium, allow: .everyone)
      let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
      var entered = "entered"
      do { _ = try await away.open("sensor", over: ether) } catch { entered = "\(error)" }
      await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
      XCTAssertEqual(entered, "denied: the portal rejects this client: HTTP \(status)")
      XCTAssertEqual(portal.requests.count, 1)
      XCTAssertEqual(ether.runningTasks, 0)
      portal.core.unexpose("sensor")
    }
  }

  /// The portal accepts the visitor, and rejects its next request. A call that waits when its connection ends gets
  /// `gone`, whatever the code of the connection's error.
  func testAPortalThatRejectsTheClientLaterEndsTheConnectionWithDenied() async throws {
    for status in [401, 403, 404, 415] {
      let portal = HttpPortal(), away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
      try portal.core.expose("sensor", over: portal.medium, allow: .everyone, actions: ["read": { _, _ in 21 }])
      var closes: [String] = []
      let sensor = try await away.open("sensor", over: ether, onClose: { closes.append("\($0)") })
      portal.statuses = [status]
      let read = await outcome { try await sensor.call("read") }
      XCTAssertEqual(read, "gone: the portal rejects this client: HTTP \(status)")
      XCTAssertEqual(closes, ["denied: the portal rejects this client: HTTP \(status)"])
      XCTAssertEqual(sensor.endReason?.code, "denied")
      portal.core.unexpose("sensor")
    }
  }

  func testAPortalThatDoesNotReadTheFormatOfTheEtherEndsItWith415AndNoRequestFollows() async throws {
    for (format, portalFormat) in [(HttpEther.Format.cbor, HttpEther.Format.json), (.json, .cbor)] {
      let portal = HttpPortal(format: portalFormat)
      try portal.core.expose("sensor", over: portal.medium, allow: .everyone)
      let away = PortalsCore(), ether = HttpEther(url: portal.url, format: format, session: portal.session)
      var entered = "entered"
      do { _ = try await away.open("sensor", over: ether) } catch { entered = "\(error)" }
      await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
      XCTAssertEqual(entered, "denied: the portal rejects this client: HTTP 415")
      XCTAssertEqual(portal.requests.count, 1)
      XCTAssertEqual(ether.runningTasks, 0)
      portal.core.unexpose("sensor")
    }
  }

  func testAFailedRequestIsRetriedAfterOneSecond() async throws {
    let portal = HttpPortal()
    portal.statuses = [500, 500]
    try portal.core.expose("sensor", over: portal.medium, allow: .everyone)
    let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
    let start = ContinuousClock.now
    let sensor = try await away.open("sensor", over: ether)
    let elapsed = ContinuousClock.now - start
    sensor.close()
    await until { ether.runningTasks == 0 }
    let first = portal.requests.first?.text ?? ""
    XCTAssertEqual(portal.requests.prefix(3).map(\.text), [first, first, first])
    XCTAssertGreaterThanOrEqual(elapsed, .seconds(2))
    portal.core.unexpose("sensor")
  }

  func testAResponseBodyOverOneMebibyteIsDiscardedAndTheConnectionIsStillPolled() async throws {
    let portal = HttpPortal()
    portal.lengths = [1_048_577, 1_048_576]  // the reply to @enter: 1 byte over the limit, then exactly at the limit
    try portal.core.expose("sensor", over: portal.medium, allow: .everyone)
    let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    sensor.close()
    await until { ether.runningTasks == 0 }
    let bodies = portal.requests.map(\.text)
    XCTAssertEqual(portal.requests.prefix(2).map { $0.response?.utf8.count }, [1_048_577, 1_048_576])
    // The first response body was discarded, so the ether polls with the same frame. The second response carried the
    // reply.
    XCTAssertEqual(bodies.dropFirst().first, bodies.first)
    XCTAssertNotEqual(bodies.dropFirst(2).first, bodies.first)
    portal.core.unexpose("sensor")
  }

  func testTheTokenIsRequestedBeforeEachRequestAndSentAsABearerTokenAndNoHeaderIsSentWithoutOne() async throws {
    let portal = HttpPortal()
    try portal.core.expose("sensor", over: portal.medium, allow: .everyone)
    let away = PortalsCore()
    var requested = 0
    let ether = HttpEther(
      url: portal.url,
      token: {
        requested += 1
        return "t\(requested)"
      }, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    _ = try await sensor.call("@describe")
    sensor.close()
    await until { ether.runningTasks == 0 }
    // Each request carries the token that was requested for it. A request that was cancelled before it reached the
    // portal may also have requested one: the ended frame cancels the in-flight request.
    let tokens = portal.requests.compactMap { $0.authorization.flatMap { Int($0.dropFirst("Bearer t".count)) } }
    XCTAssertEqual(tokens.count, portal.requests.count)
    XCTAssertEqual(tokens, Array(Set(tokens)).sorted())
    XCTAssertLessThanOrEqual(tokens.last ?? .max, requested)
    let requestsWithToken = portal.requests.count
    let ethersWithoutToken = [
      HttpEther(url: portal.url, session: portal.session),
      HttpEther(url: portal.url, token: { nil }, session: portal.session),
    ]
    for withoutToken in ethersWithoutToken {
      try await away.open("sensor", over: withoutToken).close()
      await until { withoutToken.runningTasks == 0 }
    }
    XCTAssertGreaterThan(portal.requests.count, requestsWithToken)
    XCTAssertTrue(portal.requests.dropFirst(requestsWithToken).allSatisfy { $0.authorization == nil })
    portal.core.unexpose("sensor")
  }

  func testTwoConnectionsArePolledIndependentlyAndAnEndedOneIsNoLongerPolled() async throws {
    let portal = HttpPortal()
    portal.heldNames = ["sensor"]
    for name in ["sensor", "thermostat"] { try portal.core.expose(name, over: portal.medium, allow: .everyone) }
    let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    let thermostat = try await away.open("thermostat", over: ether)
    /// The number of requests to a name, not counting the first `skipped` requests.
    func requests(to name: String, after skipped: Int) -> Int {
      portal.requests.dropFirst(skipped).filter { $0.frame?["to"] as? String == name }.count
    }
    await until { portal.heldRequests == 1 }
    let requestsBeforeHold = portal.requests.count
    await until { requests(to: "thermostat", after: requestsBeforeHold) >= 2 }  // polled while sensor's request is held
    sensor.close()  // its ended frame is sent immediately, although a request is in flight
    await until { portal.endedFrames == 1 }
    let requestsBeforeEnd = portal.requests.count
    await until { requests(to: "thermostat", after: requestsBeforeEnd) >= 2 }
    XCTAssertEqual(requests(to: "sensor", after: requestsBeforeHold), 1)
    XCTAssertEqual(requests(to: "sensor", after: requestsBeforeEnd), 0)
    XCTAssertGreaterThanOrEqual(requests(to: "thermostat", after: requestsBeforeEnd), 2)
    thermostat.close()
    await until { ether.runningTasks == 0 }
    XCTAssertEqual(portal.endedFrames, 2)
    for name in ["sensor", "thermostat"] { portal.core.unexpose(name) }
  }

  func testAfterDetachNoRequestAndNoTimerRemains() async throws {
    let portal = HttpPortal()
    portal.heldNames = ["sensor"]
    for name in ["sensor", "thermostat"] { try portal.core.expose(name, over: portal.medium, allow: .everyone) }
    let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    let thermostat = try await away.open("thermostat", over: ether)
    await until { portal.heldRequests == 1 }  // sensor's request is held, and thermostat is polled
    away.detach(ether)
    await until { portal.requestsInFlight == 0 && ether.runningTasks == 0 }
    XCTAssertEqual(portal.requestsInFlight, 0)
    XCTAssertEqual(ether.runningTasks, 0)
    XCTAssertEqual([sensor.endReason?.code, thermostat.endReason?.code], ["gone", "gone"])
    for name in ["sensor", "thermostat"] { portal.core.unexpose(name) }
  }

  func testAfterDetachTheEndedFrameIsSentEvenIfTheEtherIsReleased() async throws {
    let portal = HttpPortal()
    try portal.core.expose("sensor", over: portal.medium, allow: .everyone)
    weak var released: HttpEther?
    do {
      let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
      released = ether
      let sensor = try await away.open("sensor", over: ether)
      await until { portal.requests.count == 2 && portal.requests.last?.response != nil }
      try? await Task.sleep(for: .milliseconds(200))  // the ether has handled the response, and waits to poll
      sensor.close()
      away.detach(ether)
    }
    await until { portal.endedFrames == 1 && portal.requestsInFlight == 0 && released == nil }
    XCTAssertEqual(portal.endedFrames, 1)
    XCTAssertEqual(portal.requestsInFlight, 0)
    XCTAssertNil(released)  // the last request has finished, and nothing holds the ether
    portal.core.unexpose("sensor")
  }

  func testACallMadeWhileARequestIsHeldReplacesThatRequest() async throws {
    let portal = HttpPortal()
    portal.heldNames = ["sensor"]
    try portal.core.expose("sensor", over: portal.medium, allow: .everyone, actions: ["read": { _, _ in 21 }])
    let away = PortalsCore(), ether = HttpEther(url: portal.url, session: portal.session)
    let sensor = try await away.open("sensor", over: ether)
    await until { portal.heldRequests == 1 }
    let heldRequest = portal.requests.last
    let read = await outcome { try await sensor.call("read", timeout: .seconds(5)) }
    await until { heldRequest?.cancelled == true }
    sensor.close()
    await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
    XCTAssertEqual(read, "21")
    XCTAssertEqual(heldRequest?.cancelled, true)
    XCTAssertNil(heldRequest?.response)
    portal.core.unexpose("sensor")
  }

  /// Tests the ether without a core: frames are passed to `send` directly, and the portal holds the first request.
  func testAFrameIdenticalToTheInFlightOneIsNotSentAgainAndAFrameWithOtherEntriesReplacesIt() async {
    let portal = HttpPortal()
    portal.statuses = [0]
    let ether = HttpEther(url: portal.url, session: portal.session)
    ether.attach(receive: { _ in }, ended: { _ in })
    let enterFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"}]}"#)!
    let callFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"},{"index":2,"call":"read"}]}"#)!
    ether.send(enterFrame)
    await until { portal.requests.count == 1 }
    ether.send(enterFrame)  // the same frame again, as a core passes it when it resends
    XCTAssertEqual(ether.runningTasks, 1)
    ether.send(callFrame)
    await until { portal.requests.count == 2 && portal.requests.first?.cancelled == true }
    XCTAssertEqual(portal.requests.map(\.text), [enterFrame, callFrame].map { JsonPackager.pack($0)! })
    XCTAssertEqual(portal.requests.first?.cancelled, true)
    ether.detach()
    await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
    XCTAssertEqual(ether.runningTasks, 0)
  }

  /// Tests the ether without a core: frames are passed to `send` directly, and the portal holds the first request.
  func testAFrameThatOnlyAcknowledgesWaitsForTheResponseToTheInFlightRequest() async {
    let portal = HttpPortal()
    portal.statuses = [0]
    let ether = HttpEther(url: portal.url, session: portal.session)
    ether.attach(receive: { _ in }, ended: { _ in })
    let enterFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"}]}"#)!
    let acknowledgeFrame = JsonPackager.unpack(#"{"from":"a1","to":"sensor","sync":7,"queue":[]}"#)!
    ether.send(enterFrame)
    await until { portal.requests.count == 1 }
    ether.send(acknowledgeFrame)
    XCTAssertEqual(ether.runningTasks, 1)
    portal.release()
    await until { portal.requests.count == 2 }
    XCTAssertEqual(portal.requests.map(\.text), [enterFrame, acknowledgeFrame].map { JsonPackager.pack($0)! })
    XCTAssertEqual(portal.requests.first?.response, "")
    XCTAssertEqual(portal.requests.first?.cancelled, false)
    ether.detach()
    await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
    XCTAssertEqual(ether.runningTasks, 0)
  }

  /// Tests the ether without a core: frames are passed to `send` directly. The first request fails, and the portal
  /// holds the second one.
  func testAFrameWithEntriesPassedDuringTheDelayAfterAFailedRequestWaitsUntilTheDelayEnds() async {
    let portal = HttpPortal()
    portal.statuses = [500, 0]
    let ether = HttpEther(url: portal.url, session: portal.session)
    ether.attach(receive: { _ in }, ended: { _ in })
    let enterFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"}]}"#)!
    let callFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"},{"index":2,"call":"read"}]}"#)!
    ether.send(enterFrame)
    await until { portal.requests.first?.response != nil && portal.requestsInFlight == 0 }
    let failedAt = ContinuousClock.now
    try? await Task.sleep(for: .milliseconds(200))  // the ether has handled the response, and its delay has started
    ether.send(callFrame)
    XCTAssertEqual(ether.runningTasks, 1)
    await until { portal.requests.count == 2 }
    // The delay is 1 second from the response. `failedAt` was read up to one polling interval of `until` after the
    // response, and without the delay the second request would arrive about 200 ms after `failedAt`.
    XCTAssertGreaterThanOrEqual(ContinuousClock.now - failedAt, .milliseconds(800))
    XCTAssertEqual(portal.requests.map(\.text), [enterFrame, callFrame].map { JsonPackager.pack($0)! })
    ether.detach()
    await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
    XCTAssertEqual(ether.runningTasks, 0)
  }

  /// Tests the ether without a core: a frame is passed to `send` directly. The portal responds to the first request
  /// with `200` and an empty body, and holds the second one.
  func testWithCborAnEmptyResponseBodyCallsNothingAndTheConnectionIsStillPolled() async {
    let portal = HttpPortal(format: .cbor)
    portal.statuses = [200, 0]
    let ether = HttpEther(url: portal.url, format: .cbor, session: portal.session)
    var received: [[UInt8]] = []
    ether.attach(receive: { received.append($0) }, ended: { _ in })
    let enterFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"}]}"#)!
    ether.send(enterFrame)
    await until { portal.requests.count == 2 }
    XCTAssertEqual(portal.requests.first?.response, "")
    XCTAssertEqual(received, [])
    XCTAssertEqual(portal.requests.map(\.body), [Data(enterFrame), Data(enterFrame)])
    ether.detach()
    await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
    XCTAssertEqual(ether.runningTasks, 0)
  }

  /// Tests the ether without a core: a frame is passed to `send` directly. The portal responds to the first request
  /// with `200` and an empty body, and holds the second one.
  func testWithAShortPollIntervalAnIdleConnectionIsPolledAfterThatInterval() async {
    let portal = HttpPortal()
    portal.statuses = [200, 0]
    let ether = HttpEther(url: portal.url, session: portal.session, pollInterval: .milliseconds(200))
    ether.attach(receive: { _ in }, ended: { _ in })
    let enterFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"}]}"#)!
    ether.send(enterFrame)
    await until { portal.requests.first?.response != nil }
    let respondedAt = ContinuousClock.now
    await until { portal.requests.count == 2 }
    // `respondedAt` was read up to one polling interval of `until` after the response.
    let elapsed = ContinuousClock.now - respondedAt
    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(150))
    XCTAssertLessThan(elapsed, .milliseconds(800))
    XCTAssertEqual(portal.requests.map(\.text), [enterFrame, enterFrame].map { JsonPackager.pack($0)! })
    ether.detach()
    await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
    XCTAssertEqual(ether.runningTasks, 0)
  }

  /// Tests the ether without a core: a frame is passed to `send` directly. The first request fails, and the portal
  /// holds the second one.
  func testWithAShortRetryDelayTheFrameOfAFailedRequestIsSentAgainAfterThatDelay() async {
    let portal = HttpPortal()
    portal.statuses = [500, 0]
    let ether = HttpEther(url: portal.url, session: portal.session, retryDelay: .milliseconds(200))
    ether.attach(receive: { _ in }, ended: { _ in })
    let enterFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"}]}"#)!
    ether.send(enterFrame)
    await until { portal.requests.first?.response != nil }
    let failedAt = ContinuousClock.now
    await until { portal.requests.count == 2 }
    // `failedAt` was read up to one polling interval of `until` after the response.
    let elapsed = ContinuousClock.now - failedAt
    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(150))
    XCTAssertLessThan(elapsed, .milliseconds(800))
    XCTAssertEqual(portal.requests.map(\.text), [enterFrame, enterFrame].map { JsonPackager.pack($0)! })
    ether.detach()
    await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
    XCTAssertEqual(ether.runningTasks, 0)
  }

  /// Tests the ether without a core: a frame is passed to `send` directly. The portal holds both requests without a
  /// response.
  func testWithAShortRequestTimeoutARequestWithoutAResponseFailsAfterThatTimeAndItsFrameIsSentAgain() async {
    let portal = HttpPortal()
    portal.statuses = [0, 0]
    let ether = HttpEther(url: portal.url, session: portal.session, requestTimeout: .milliseconds(300))
    ether.attach(receive: { _ in }, ended: { _ in })
    let enterFrame = JsonPackager.unpack(
      #"{"from":"a1","to":"sensor","sync":0,"queue":[{"index":1,"call":"@enter"}]}"#)!
    ether.send(enterFrame)
    await until { portal.requests.count == 1 }
    let arrivedAt = ContinuousClock.now
    await until { portal.requests.first?.cancelled == true }
    // The timeout starts before the request reaches the portal, and `arrivedAt` was read up to one polling interval
    // of `until` after it did.
    let elapsed = ContinuousClock.now - arrivedAt
    await until { portal.requests.count == 2 }
    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(200))
    XCTAssertLessThan(elapsed, .milliseconds(800))
    XCTAssertEqual(portal.requests.map(\.text), [enterFrame, enterFrame].map { JsonPackager.pack($0)! })
    ether.detach()
    await until { ether.runningTasks == 0 && portal.requestsInFlight == 0 }
    XCTAssertEqual(ether.runningTasks, 0)
  }
}
