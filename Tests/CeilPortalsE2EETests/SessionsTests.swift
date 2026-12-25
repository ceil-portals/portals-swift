// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortalsE2EE
import CryptoKit
import Foundation
import XCTest

/// Tests of `E2EESessions`. Most of them play one scenario of `sessions.json`: each step is one input to one side at a
/// set time, and the outputs must be exactly the ones that the scenario states, in order.
final class SessionsTests: XCTestCase {
  func testAFrameWithNoSessionIsDroppedAndStartsAHandshake() throws { try play(9) }

  func testADataMessageAfterAForgedInitiationReturnsNoFrameAndNoRemoteSide() throws { try play(10) }

  func testTheSameInitiationAgainGetsTheSameResponseAndNoOtherEphemeralKey() throws { try play(11) }

  func testAReplayedInitiationDoesNotReplaceTheCurrentSession() throws { try play(12) }

  func testFramesArriveWhenBothSidesStartAtTheSameTime() throws { try play(13) }

  func testAnUnconfirmedSessionBecomesCurrentAndTheOneBeforeItStillDecryptsMessages() throws { try play(14) }

  func testAReportThatNoSessionExistsStartsAHandshakeAndLosesNoFrame() throws { try play(15) }

  func testADataMessageThatArrivesTwiceIsNotReported() throws { try play(16) }

  func testSilenceOfFiveSecondsStartsAHandshake() throws { try play(17) }

  func testEachLimitReplacesOrForgetsTheOldest() throws { try play(18) }

  /// The scenario lowers the limit to 3.
  func testASessionSendsNoMoreDataMessagesThanItsLimit() throws { try play(19) }

  /// The default is also the highest number, 2^32, so the limit can only be lowered.
  func testANumberOfDataMessagesOutsideTheLimitsIsRefused() {
    for (number, isAccepted) in [(-1, false), (0, false), (1, true), (4_294_967_296, true), (4_294_967_297, false)] {
      XCTAssertEqual(E2EESessions(privateKey: PrivateKey(), maxDataMessages: number) != nil, isAccepted, "\(number)")
    }
  }

  func testAnOldSessionIsReplacedAndThenForgotten() throws { try play(20) }

  func testFramesThatCannotBeSentAndEmptyFramesAreDropped() throws { try play(21) }

  func testTheRemoteSideOfAFrameIsTheOneOfItsSession() throws { try play(22) }

  func testEachScenarioIsPlayedByOneOfTheseTests() throws {
    XCTAssertEqual(try Self.scenarios.get().scenarios.map(\.test), Array(9 ... 22))
  }

  /// Alice and bob are created with the two initializers. Bob sends one data message, which is his limit.
  func testTwoSidesWithTheDefaultParametersExchangeFrames() throws {
    let aliceKey = PrivateKey(), bobKey = PrivateKey()
    let alice = E2EESessions(privateKey: aliceKey)
    let bob = try XCTUnwrap(E2EESessions(privateKey: bobKey, maxDataMessages: 1))
    let toAlice = RemoteSide(address: "alice", key: aliceKey.publicKey)
    let toBob = RemoteSide(address: "bob", key: bobKey.publicKey)
    let initiation = try payload(alice.send([1], to: toBob))
    let response = try payload(bob.receive(initiation, from: "alice"))
    let empty = try payload(alice.receive(response, from: "bob"))
    XCTAssertEqual(bob.receive(empty, from: "alice"), [.state(for: toAlice)])
    XCTAssertEqual(bob.receive(try payload(alice.send([1], to: toBob)), from: "alice"), [.frame([1], from: toAlice)])
    XCTAssertEqual(alice.receive(try payload(bob.send([2], to: toAlice)), from: "bob"), [.frame([2], from: toBob)])
    // Each side uses another ephemeral key in another handshake: the 32 bytes after the type.
    let another = try payload(alice.send([1], to: RemoteSide(address: "carol", key: bobKey.publicKey)))
    XCTAssertEqual(another.count, initiation.count)
    XCTAssertNotEqual(another.prefix(33), initiation.prefix(33))
    let anotherResponse = try payload(bob.receive(another, from: "alice"))
    XCTAssertEqual(anotherResponse.count, response.count)
    XCTAssertNotEqual(anotherResponse.prefix(33), response.prefix(33))
  }

  func testAFrameOfOneByteArrivesAndAFrameOfZeroBytesDoesNot() throws {
    let aliceKey = PrivateKey(), bobKey = PrivateKey()
    let alice = E2EESessions(privateKey: aliceKey), bob = E2EESessions(privateKey: bobKey)
    let toBob = RemoteSide(address: "bob", key: bobKey.publicKey)
    let response = try payload(bob.receive(payload(alice.send([], to: toBob)), from: "alice"))
    _ = bob.receive(try payload(alice.receive(response, from: "bob")), from: "alice")
    let fromAlice = RemoteSide(address: "alice", key: aliceKey.publicKey)
    XCTAssertEqual(bob.receive(try payload(alice.send([0], to: toBob)), from: "alice"), [.frame([0], from: fromAlice)])
    XCTAssertEqual(bob.receive(try payload(alice.send([], to: toBob)), from: "alice"), [])
  }

  /// Carol's current session is older than the previous one, so it is forgotten first. She derived its keys at 0, when
  /// dave's initiation arrived, and it became current after the session whose keys she derived at 1.
  func testARemoteSideWithOnlyAPreviousSessionIsHeld() throws {
    var now = 0
    let carolKey = PrivateKey(), daveKey = PrivateKey()
    let carol = E2EESessions(privateKey: carolKey, now: { now }), dave = E2EESessions(privateKey: daveKey, now: { now })
    let toCarol = RemoteSide(address: "carol", key: carolKey.publicKey)
    let toDave = RemoteSide(address: "dave", key: daveKey.publicKey)
    let responseToDave = try payload(carol.receive(payload(dave.send([1], to: toCarol)), from: "dave"))
    now = 1
    let responseToCarol = try payload(dave.receive(payload(carol.send([1], to: toDave)), from: "carol"))
    let emptyOfCarol = try payload(carol.receive(responseToCarol, from: "dave"))
    let emptyOfDave = try payload(dave.receive(responseToDave, from: "carol"))
    XCTAssertEqual(carol.receive(emptyOfDave, from: "dave"), [.state(for: toDave)])
    XCTAssertEqual(dave.receive(emptyOfCarol, from: "carol"), [.state(for: toCarol)])
    let late = try payload(dave.send([2], to: toCarol))
    now = 7_200_001
    XCTAssertEqual(carol.receive(late, from: "dave"), [.frame([2], from: toDave)])
  }

  /// An application passes an empty payload on a timer, so that what has reached its age is forgotten on time. No
  /// output shows what is forgotten. The time of the payload shows that it is an input: a second has passed, although
  /// the clock is set back after it.
  func testAnEmptyPayloadIsAnInput() {
    var now = 0
    let alice = E2EESessions(privateKey: PrivateKey(), now: { now })
    let toBob = RemoteSide(address: "bob", key: PrivateKey().publicKey)
    XCTAssertEqual(alice.send([1], to: toBob).count, 1)
    now = 1_000
    XCTAssertEqual(alice.receive([], from: ""), [])
    now = 0
    XCTAssertEqual(alice.send([1], to: toBob).count, 1, "a second after the initiation, it is not sent again")
  }

  func testRemoteSidesAreEqualIfTheirAddressesAndKeysAre() throws {
    let key = PrivateKey().publicKey, copy = try PublicKey(rawRepresentation: key.rawRepresentation)
    let alice = RemoteSide(address: "alice", key: key)
    XCTAssertEqual(alice, RemoteSide(address: "alice", key: copy))
    XCTAssertEqual(alice.hashValue, RemoteSide(address: "alice", key: copy).hashValue)
    XCTAssertNotEqual(alice, RemoteSide(address: "bob", key: key))
    XCTAssertNotEqual(alice, RemoteSide(address: "alice", key: PrivateKey().publicKey))
  }

  private typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey
  private typealias PublicKey = Curve25519.KeyAgreement.PublicKey

  /// The first output, which must be a payload.
  private func payload(_ outputs: [E2EESessions.Output]) throws -> [UInt8] {
    guard case .payload(let payload, _) = try XCTUnwrap(outputs.first) else {
      XCTFail("the first output is not a payload: \(outputs)")
      return []
    }
    return payload
  }

  private static let scenarios = Result { try testCases("sessions.json") as Scenarios }

  /// Plays the scenario of a test number, and stops at the first step whose outputs are not the stated ones.
  private func play(_ test: Int) throws {
    let scenarios = try Self.scenarios.get().scenarios, scenario = try XCTUnwrap(scenarios.first { $0.test == test })
    XCTAssertGreaterThan(scenario.steps.count, 0)
    var now = 0
    let sides = try scenario.sides.mapValues { side in
      var keys = side.ephemeralPrivate[...]
      let sessions = E2EESessions(
        privateKey: try PrivateKey(rawRepresentation: bytes(hex: side.staticPrivate)),
        maxDataMessages: side.limits?.dataMessages ?? 1 << 32,
        ephemeralKey: {
          guard let key = keys.popFirst().flatMap({ try? PrivateKey(rawRepresentation: bytes(hex: $0)) }) else {
            XCTFail("scenario \(test): a side requested more ephemeral keys than the scenario has")
            return PrivateKey()
          }
          return key
        },
        now: { now })
      return try XCTUnwrap(sessions)
    }
    for (index, step) in scenario.steps.enumerated() {
      let side = try XCTUnwrap(sides[step.side]), input = step.input
      now = step.at
      let outputs: [E2EESessions.Output]
      if input.kind == "send" {
        let key = try PublicKey(rawRepresentation: bytes(hex: XCTUnwrap(input.key)))
        outputs = side.send(
          bytes(hex: try XCTUnwrap(input.frame)), to: RemoteSide(address: input.address, key: key))
      } else {
        XCTAssertEqual(input.kind, "arrive")
        outputs = side.receive(bytes(hex: try XCTUnwrap(input.payload)), from: input.address)
      }
      guard outputs.map(Item.init) == step.outputs else {
        return XCTFail(
          "scenario \(test), step \(index + 1) (\(step.side), \(step.at) ms): \(step.note ?? "")\n"
            + "expected \(step.outputs)\ngot \(outputs.map(Item.init))")
      }
    }
  }
}

/// The scenarios of `sessions.json`.
private struct Scenarios: Decodable {
  struct Scenario: Decodable {
    let test: Int, sides: [String: Side], steps: [Step]
  }

  struct Side: Decodable {
    let staticPrivate: String, ephemeralPrivate: [String], limits: Limits?
  }

  /// The limit that a scenario lowers.
  struct Limits: Decodable {
    let dataMessages: Int
  }

  struct Step: Decodable {
    let at: Int, side: String, note: String?, input: Item, outputs: [Item]
  }

  let scenarios: [Scenario]
}

/// An input or an output of a step, with its bytes in hex.
private struct Item: Decodable, Equatable {
  let kind: String, address: String
  var key: String?, frame: String?, payload: String?
}

extension Item {
  init(_ output: E2EESessions.Output) {
    switch output {
    case .payload(let payload, to: let address):
      self.init(kind: "payload", address: address, payload: hex(payload))
    case .frame(let frame, from: let side):
      self.init(kind: "frame", address: side.address, key: hex(side.key.rawRepresentation), frame: hex(frame))
    case .state(for: let side):
      self.init(kind: "state", address: side.address, key: hex(side.key.rawRepresentation))
    }
  }
}

private func hex(_ bytes: some Sequence<UInt8>) -> String {
  bytes.map { String(format: "%02x", $0) }.joined()
}
