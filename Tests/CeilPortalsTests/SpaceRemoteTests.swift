// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import Foundation
import XCTest

/// Tests of `SpaceRemote` and `openSpace`. The space runs in the test process: a `PortalsCore` exposes it over a
/// `LocalMedium`, and another core enters it with `openSpace`.
@MainActor final class SpaceRemoteTests: XCTestCase {
  func testEachActionSendsThePayloadOfTheSpaceTypeAndAnErrorOfTheSpaceArrivesWithItsCodeAndMessage() async throws {
    let space = ObservedSpace()
    let (remote, host, core) = try await entered(space.actions)
    let node = await outcome { try await remote.schema(["limits", "high"]) }
    let nowhere = await outcome { try await remote.schema(["limits", "middle"]) }
    let celsius = await outcome { try await remote.get(["celsius"]) }
    let set = await outcome {
      try await remote.set(["target"], 20)
      return nil
    }
    let unset = await outcome {
      try await remote.set(["limits", "low"], nil)
      return nil
    }
    let reset = await outcome { try await remote.call(["reset"]) }
    let nudged = await outcome { try await remote.call(["nudge"], 2) }
    let echoed = await outcome { try await remote.call(["echo"], NSNull()) }
    let refused = await outcome { try await remote.call(["nudge"], "two") }
    host.close()
    core.unexpose("thermostat")
    XCTAssertEqual(
      space.received,
      [
        "schema nothing", "schema nothing", #"get ["celsius"]"#, #"set [["target"],20]"#,
        #"set [["limits","low"],null]"#, #"call [["reset"]]"#, #"call [["nudge"],2]"#, #"call [["echo"],null]"#,
        #"call [["nudge"],"two"]"#,
      ])
    XCTAssertEqual(node, #"{"key":"high","meta":{"writable":true},"type":"number"}"#)
    XCTAssertEqual(nowhere, "unknown")
    XCTAssertEqual(celsius, "21.5")
    XCTAssertEqual(set, "nothing")
    XCTAssertEqual(unset, "failed")
    XCTAssertEqual(reset, "nothing")
    XCTAssertEqual(nudged, "20")
    XCTAssertEqual(echoed, "null")
    XCTAssertEqual(refused, "failed: the payload does not match the expected type")
  }

  func testAnObserverReceivesTheValueOfItsPathAfterAChangeAtItUnderItAndAboveItAndNothingAfterAChangeElsewhere()
    async throws
  {
    let space = ObservedSpace()
    let (remote, host, core) = try await entered(space.actions)
    var limits: [String] = [], celsius: [String] = []
    let stopLimits = try await remote.observe(["limits"]) { limits.append(json($0)) }
    // With `celsius` observed too, the space notifies this side of a change there.
    let stopCelsius = try await remote.observe(["celsius"]) { celsius.append(json($0)) }
    space.change(["limits"], to: ["low": 4, "high": 30])
    await until { limits.count == 1 }
    space.change(["limits", "high"], to: 28)
    await until { limits.count == 2 }
    space.change([], to: ["celsius": 21.5, "target": 18, "limits": ["low": 3, "high": 28]] as [String: Any])
    await until { limits.count == 3 && celsius.count == 1 }
    space.change(["celsius"], to: 22)
    await until { celsius.count == 2 }
    space.change(["limits", "low"], to: 2)
    await until { limits.count == 4 }
    await stopLimits()
    await stopCelsius()
    host.close()
    core.unexpose("thermostat")
    XCTAssertEqual(
      limits, [#"{"high":30,"low":4}"#, #"{"high":28,"low":4}"#, #"{"high":28,"low":3}"#, #"{"high":28,"low":2}"#])
    XCTAssertEqual(celsius, ["21.5", "22"])
    XCTAssertEqual(space.gets, 6)
  }

  func testFunctionsAtOnePathShareOneObservationThatEndsWhenTheLastOneStops() async throws {
    let space = ObservedSpace()
    let (remote, host, core) = try await entered(space.actions)
    var first: [String] = [], second: [String] = [], whole: [String] = []
    let stopFirst = try await remote.observe(["target"]) { first.append(json($0)) }
    let stopSecond = try await remote.observe(["target"]) { second.append(json($0)) }
    // A function that observes the whole space receives every change, which shows when a change has been read.
    let stopWhole = try await remote.observe([]) { whole.append(json(($0 as? [String: Any])?["target"])) }
    space.change(["target"], to: 19)
    await until { first.count == 1 && second.count == 1 && whole.count == 1 }
    await stopFirst()
    space.change(["target"], to: 20)
    await until { second.count == 2 && whole.count == 2 }
    await stopSecond()
    space.change(["target"], to: 21)
    await until { whole.count == 3 }
    await stopWhole()
    host.close()
    core.unexpose("thermostat")
    XCTAssertEqual(
      space.received.filter { $0.hasPrefix("observe") },
      [#"observe [["target"]]"#, "observe [[]]", #"observe [["target"],true]"#, "observe [[],true]"])
    XCTAssertEqual(first, ["19"])
    XCTAssertEqual(second, ["19", "20"])
    XCTAssertEqual(whole, ["19", "20", "21"])
  }

  func testObserveThrowsTheErrorOfTheSpaceOrUnknownWithoutNotificationsAndOpenSpaceRejectsActionsWithChanged()
    async throws
  {
    // A space without `observe`.
    let (plain, plainHost, plainCore) = try await entered(thermostat())
    let withoutObserve = await outcome {
      _ = try await plain.observe(["celsius"]) { _ in }
      return "observing"
    }
    plainHost.close()
    plainCore.unexpose("thermostat")
    // A space that rejects `observe` with `unknown`: nothing stays registered, so the next `observe` is sent again.
    let space = ObservedSpace(refusesObserve: true)
    let (remote, host, core) = try await entered(space.actions)
    var rejected: [String] = []
    for _ in 1...2 {
      rejected.append(
        await outcome {
          _ = try await remote.observe(["target"]) { _ in }
          return "observing"
        })
    }
    host.close()
    core.unexpose("thermostat")
    // A remote created without `subscribe`.
    var sent: [String] = []
    let unsubscribed = SpaceRemote({ action, _ in
      sent.append(action)
      return nil
    })
    let unnotified = await outcome {
      _ = try await unsubscribed.observe([]) { _ in }
      return "observing"
    }
    // `openSpace` with `changed` among the actions.
    let opening = await outcome {
      _ = try await PortalsCore().openSpace(
        "thermostat", over: LocalMedium().ether(), actions: ["changed": { _ in nil }])
      return "entered"
    }
    XCTAssertEqual(withoutObserve, "unknown")
    XCTAssertEqual(rejected, ["unknown", "unknown"])
    XCTAssertEqual(space.received, [#"observe [["target"]]"#, #"observe [["target"]]"#])
    XCTAssertEqual(unnotified, "unknown: this remote is not notified of changes: enter the space with openSpace")
    XCTAssertEqual(sent, [])
    XCTAssertEqual(opening, #"failed: actions must not include "changed": openSpace provides it"#)
  }

  /// The space calls `@describe` on each visitor from its action `caller`. The first visitor enters without a timeout,
  /// and the second with one.
  func testOpenSpacePassesTheDescriptionAndTheTypeToOpenAndItsVisitorListsChangedAmongItsActions() async throws {
    let medium = LocalMedium(), core = PortalsCore(), away = PortalsCore()
    var actions = thermostat()
    actions["caller"] = { _, visitor in try await visitor.call("@describe") }
    try core.expose("thermostat", over: medium, type: "space", allow: .everyone, actions: actions)
    let (_, phone) = try await away.openSpace("thermostat", over: medium.ether(), description: "alice's phone")
    let (_, panel) = try await away.openSpace(
      "thermostat", over: medium.ether(), description: "a panel", type: "space", timeout: .seconds(5))
    let withNoType = await outcome { try await phone.call("caller") }
    let withAType = await outcome { try await panel.call("caller") }
    phone.close()
    panel.close()
    core.unexpose("thermostat")
    XCTAssertEqual(withNoType, #"{"actions":{"changed":{}},"description":"alice's phone"}"#)
    XCTAssertEqual(withAType, #"{"actions":{},"description":"a panel","type":"space"}"#)
  }

  func testNotificationsThatArriveDuringAReadResultInExactlyOneMoreReadWhichPassesTheLatestValue() async throws {
    let space = ObservedSpace()
    let (remote, host, core) = try await entered(space.actions)
    var received: [String] = []
    let stop = try await remote.observe(["celsius"]) { received.append(json($0)) }
    space.holding = true
    space.change(["celsius"], to: 22)
    await until { space.gets == 1 }
    // Each notification arrives and is handled on its own while the first read waits.
    for celsius in [23, 24, 25] {
      let notified = space.notified
      space.change(["celsius"], to: celsius)
      await until { space.notified == notified + 1 }
    }
    space.release()
    await until { received.count == 2 }
    await stop()
    host.close()
    core.unexpose("thermostat")
    XCTAssertEqual(received, ["22", "25"])
    XCTAssertEqual(space.gets, 2)
  }

  /// Exposes `actions` as the space `thermostat` on a new core, over a `LocalMedium`, and enters it with `openSpace`
  /// from another core. The caller keeps the exposing core for as long as the test runs.
  private func entered(_ actions: Actions) async throws -> (remote: SpaceRemote, host: HostSide, core: PortalsCore) {
    let medium = LocalMedium(), core = PortalsCore(), visitor = PortalsCore()
    try core.expose("thermostat", over: medium, type: "space", allow: .everyone, actions: actions)
    let opened = try await visitor.openSpace("thermostat", over: medium.ether())
    let (remote, host) = (opened.remote, opened.host)  // the result is read by its labels
    return (remote, host, core)
  }
}
