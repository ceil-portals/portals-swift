// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import Foundation
import XCTest

/// Tests of `EnvRemote` and `openEnv`. The env runs in the test process: a `PortalsCore` exposes it over a
/// `LocalMedium`, and another core enters it with `openEnv`.
@MainActor final class EnvRemoteTests: XCTestCase {
  func testEachActionSendsThePayloadOfTheEnvTypeAndAnErrorOfTheEnvArrivesWithItsCodeAndMessage() async throws {
    let env = ObservedEnv()
    let (remote, host, core) = try await entered(env.actions)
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
      env.received,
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

  func testAnObserverReceivesTheValueOfItsPlaceAfterAChangeAtItUnderItAndAboveItAndNothingAfterAChangeElsewhere()
    async throws
  {
    let env = ObservedEnv()
    let (remote, host, core) = try await entered(env.actions)
    var limits: [String] = [], celsius: [String] = []
    let stopLimits = try await remote.observe(["limits"]) { limits.append(json($0)) }
    // With `celsius` observed too, the env notifies this side of a change there.
    let stopCelsius = try await remote.observe(["celsius"]) { celsius.append(json($0)) }
    env.change(["limits"], to: ["low": 4, "high": 30])
    await until { limits.count == 1 }
    env.change(["limits", "high"], to: 28)
    await until { limits.count == 2 }
    env.change([], to: ["celsius": 21.5, "target": 18, "limits": ["low": 3, "high": 28]] as [String: Any])
    await until { limits.count == 3 && celsius.count == 1 }
    env.change(["celsius"], to: 22)
    await until { celsius.count == 2 }
    env.change(["limits", "low"], to: 2)
    await until { limits.count == 4 }
    await stopLimits()
    await stopCelsius()
    host.close()
    core.unexpose("thermostat")
    XCTAssertEqual(
      limits, [#"{"high":30,"low":4}"#, #"{"high":28,"low":4}"#, #"{"high":28,"low":3}"#, #"{"high":28,"low":2}"#])
    XCTAssertEqual(celsius, ["21.5", "22"])
    XCTAssertEqual(env.gets, 6)
  }

  func testFunctionsAtOnePlaceShareOneObservationThatEndsWhenTheLastOneStops() async throws {
    let env = ObservedEnv()
    let (remote, host, core) = try await entered(env.actions)
    var first: [String] = [], second: [String] = [], whole: [String] = []
    let stopFirst = try await remote.observe(["target"]) { first.append(json($0)) }
    let stopSecond = try await remote.observe(["target"]) { second.append(json($0)) }
    // An observer of the whole env receives every change, which shows when a change has been read.
    let stopWhole = try await remote.observe([]) { whole.append(json(($0 as? [String: Any])?["target"])) }
    env.change(["target"], to: 19)
    await until { first.count == 1 && second.count == 1 && whole.count == 1 }
    await stopFirst()
    env.change(["target"], to: 20)
    await until { second.count == 2 && whole.count == 2 }
    await stopSecond()
    env.change(["target"], to: 21)
    await until { whole.count == 3 }
    await stopWhole()
    host.close()
    core.unexpose("thermostat")
    XCTAssertEqual(
      env.received.filter { $0.hasPrefix("observe") },
      [#"observe [["target"]]"#, "observe [[]]", #"observe [["target"],true]"#, "observe [[],true]"])
    XCTAssertEqual(first, ["19"])
    XCTAssertEqual(second, ["19", "20"])
    XCTAssertEqual(whole, ["19", "20", "21"])
  }

  func testObserveThrowsTheErrorOfTheEnvOrUnknownWithoutNotificationsAndOpenEnvRejectsActionsWithChanged()
    async throws
  {
    // An env without `observe`.
    let (plain, plainHost, plainCore) = try await entered(thermostat())
    let withoutObserve = await outcome {
      _ = try await plain.observe(["celsius"]) { _ in }
      return "observing"
    }
    plainHost.close()
    plainCore.unexpose("thermostat")
    // An env that rejects `observe` with `unknown`: nothing stays registered, so the next `observe` is sent again.
    let env = ObservedEnv(refusesObserve: true)
    let (remote, host, core) = try await entered(env.actions)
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
    // A remote created without `hear`.
    var sent: [String] = []
    let unheard = EnvRemote({ action, _ in
      sent.append(action)
      return nil
    })
    let unnotified = await outcome {
      _ = try await unheard.observe([]) { _ in }
      return "observing"
    }
    // `openEnv` with `changed` among the actions.
    let opening = await outcome {
      _ = try await PortalsCore().openEnv("thermostat", over: LocalMedium().ether(), actions: ["changed": { _ in nil }])
      return "entered"
    }
    XCTAssertEqual(withoutObserve, "unknown")
    XCTAssertEqual(rejected, ["unknown", "unknown"])
    XCTAssertEqual(env.received, [#"observe [["target"]]"#, #"observe [["target"]]"#])
    XCTAssertEqual(unnotified, "unknown: this remote is not notified of changes: enter the env with openEnv")
    XCTAssertEqual(sent, [])
    XCTAssertEqual(opening, #"failed: actions must not include "changed": openEnv provides it"#)
  }

  func testNotificationsThatArriveDuringAReadResultInExactlyOneMoreReadWhichPassesTheLatestValue() async throws {
    let env = ObservedEnv()
    let (remote, host, core) = try await entered(env.actions)
    var received: [String] = []
    let stop = try await remote.observe(["celsius"]) { received.append(json($0)) }
    env.holding = true
    env.change(["celsius"], to: 22)
    await until { env.gets == 1 }
    // Each notification arrives and is handled on its own while the first read waits.
    for celsius in [23, 24, 25] {
      let notified = env.notified
      env.change(["celsius"], to: celsius)
      await until { env.notified == notified + 1 }
    }
    env.release()
    await until { received.count == 2 }
    await stop()
    host.close()
    core.unexpose("thermostat")
    XCTAssertEqual(received, ["22", "25"])
    XCTAssertEqual(env.gets, 2)
  }

  /// Exposes `actions` as the env `thermostat` on a core of its own, over a `LocalMedium`, and enters it with `openEnv`
  /// from another core. The caller keeps the exposing core for as long as the test runs.
  private func entered(_ actions: Actions) async throws -> (remote: EnvRemote, host: HostSide, core: PortalsCore) {
    let medium = LocalMedium(), core = PortalsCore(), visitor = PortalsCore()
    try core.expose("thermostat", over: medium, type: "env", allow: .everyone, actions: actions)
    let (remote, host) = try await visitor.openEnv("thermostat", over: medium.ether())
    return (remote, host, core)
  }
}
