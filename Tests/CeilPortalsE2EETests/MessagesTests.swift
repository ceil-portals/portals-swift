// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

@testable import CeilPortalsE2EE
import CryptoKit
import Foundation
import XCTest

/// Tests of the key texts, the handshake and the data messages, with the values of `vectors.json`. Alice is the
/// initiator of the handshake in that file, and bob is the responder.
final class MessagesTests: XCTestCase {
  private var vectors: Vectors!
  private var alice: PrivateKey!, aliceEphemeral: PrivateKey!, bob: PrivateKey!, bobEphemeral: PrivateKey!

  override func setUpWithError() throws {
    vectors = try testCases("vectors.json")
    alice = try PrivateKey(rawRepresentation: vectors.initiator.staticPrivate)
    aliceEphemeral = try PrivateKey(rawRepresentation: vectors.initiator.ephemeralPrivate)
    bob = try PrivateKey(rawRepresentation: vectors.responder.staticPrivate)
    bobEphemeral = try PrivateKey(rawRepresentation: vectors.responder.ephemeralPrivate)
  }

  /// No test would read a section of the file that `Vectors` does not have.
  func testVectorsHasEverySectionOfTheFile() throws {
    struct Section: Decodable { init(from decoder: any Decoder) {} }
    let file: [String: Section] = try testCases("vectors.json")
    let sections = Mirror(reflecting: vectors!).children.compactMap { $0.label?.replacing("_", with: "") }
    XCTAssertEqual(Set(file.keys).subtracting(sections), [])
  }

  func testEveryMessageOfTheTestCasesIsReproduced() throws {
    for (key, bytes) in [
      (alice!, vectors.initiator.staticPublic), (aliceEphemeral!, vectors.initiator.ephemeralPublic),
      (bob!, vectors.responder.staticPublic), (bobEphemeral!, vectors.responder.ephemeralPublic),
    ] {
      XCTAssertEqual([UInt8](key.publicKey.rawRepresentation), bytes)
    }
    XCTAssertEqual(KeyText.write(alice.publicKey), vectors.initiator.staticPublicInLink)
    XCTAssertEqual(KeyText.write(bob.publicKey), vectors.responder.staticPublicInLink)
    // `webpoint` is the name of the Portals relay. A link to an address on it is `webpoint:<address>.<public key>`.
    XCTAssertEqual("webpoint:\(vectors.responder.address).\(KeyText.write(bob.publicKey))", vectors.link)

    XCTAssertEqual(Handshake.name, vectors.name)
    XCTAssertEqual([UInt8](Handshake.prologue), vectors.prologue)
    var initiator = Handshake(alice, responder: bob.publicKey), responder = Handshake(bob, responder: bob.publicKey)
    let initiation = try initiator.writeInitiation(aliceEphemeral)
    XCTAssertEqual(initiation, vectors.initiation)
    let decrypted = try responder.readInitiation(initiation)
    XCTAssertEqual([UInt8](decrypted.initiator.rawRepresentation), vectors.initiator.staticPublic)
    let response = try responder.writeResponse(bobEphemeral, to: decrypted)
    XCTAssertEqual(response, vectors.response)
    _ = try initiator.readResponse(response, aliceEphemeral)
    for handshake in [initiator, responder] {
      XCTAssertEqual([UInt8](handshake.hash), vectors.handshakeHash)
      XCTAssertEqual(handshake.split().toResponder, SymmetricKey(data: vectors.keys.initiatorToResponder))
      XCTAssertEqual(handshake.split().toInitiator, SymmetricKey(data: vectors.keys.responderToInitiator))
    }

    XCTAssertEqual(Set(vectors.data.map(\.from)), ["initiator", "responder"])
    for data in vectors.data {
      let key = data.from == "initiator" ? initiator.split().toResponder : initiator.split().toInitiator
      let session = Session(sendKey: key, receiveKey: key, at: 0, sent: data.counter)
      XCTAssertEqual(try session.encrypt(data.frame), data.message)
      XCTAssertEqual(session.receive(data.message), .accepted(data.frame))
    }
  }

  /// The handshake messages of the published vector carry payloads.
  func testThePublishedNoiseVectorIsReproduced() throws {
    guard let path = ProcessInfo.processInfo.environment["NOISE_VECTORS"] else {
      throw XCTSkip("NOISE_VECTORS is not set. Set it to the path of cacophony.txt, the test vectors of cacophony")
    }
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
    let published = try XCTUnwrap(file?["vectors"] as? [[String: Any]])
    let vector = try XCTUnwrap(published.first { $0["protocol_name"] as? String == Handshake.name })
    func field(_ name: String) throws -> [UInt8] { bytes(hex: try XCTUnwrap(vector[name] as? String)) }
    let messages = try XCTUnwrap(vector["messages"] as? [[String: String]]).map {
      (payload: bytes(hex: try XCTUnwrap($0["payload"])), ciphertext: bytes(hex: try XCTUnwrap($0["ciphertext"])))
    }
    XCTAssertEqual(messages.count, 6)

    let own = try PrivateKey(rawRepresentation: field("init_static"))
    let ephemeral = try PrivateKey(rawRepresentation: field("init_ephemeral"))
    let remote = try PublicKey(rawRepresentation: field("init_remote_static"))
    var initiator = Handshake(own, responder: remote, prologue: Data(try field("init_prologue")))
    let initiation = try initiator.writeInitiation(ephemeral, payload: Data(messages[0].payload))
    XCTAssertEqual(initiation, [PayloadType.initiation] + messages[0].ciphertext)

    let responderKey = try PrivateKey(rawRepresentation: field("resp_static"))
    var responder = Handshake(
      responderKey, responder: responderKey.publicKey, prologue: Data(try field("resp_prologue")))
    let decrypted = try responder.readInitiation(initiation)
    XCTAssertEqual([UInt8](decrypted.payload), messages[0].payload)
    let response = try responder.writeResponse(
      PrivateKey(rawRepresentation: field("resp_ephemeral")), to: decrypted, payload: Data(messages[1].payload))
    XCTAssertEqual(response, [PayloadType.response] + messages[1].ciphertext)
    XCTAssertEqual([UInt8](try initiator.readResponse(response, ephemeral)), messages[1].payload)

    let hash = try field("handshake_hash")
    XCTAssertEqual([UInt8](initiator.hash), hash)
    XCTAssertEqual([UInt8](responder.hash), hash)
    XCTAssertEqual(initiator.split().toResponder, responder.split().toResponder)
    XCTAssertEqual(initiator.split().toInitiator, responder.split().toInitiator)
    // The initiator writes the third message, the responder the fourth, and so on. Each direction counts from 0.
    for (at, message) in messages.dropFirst(2).enumerated() {
      let key = at % 2 == 0 ? initiator.split().toResponder : initiator.split().toInitiator
      XCTAssertEqual([UInt8](try key.encrypt(message.payload, counter: UInt64(at / 2))), message.ciphertext)
      XCTAssertEqual([UInt8](try key.decrypt(message.ciphertext, counter: UInt64(at / 2))), message.payload)
    }
  }

  func testAMessageWithAChangedBitCannotBeDecrypted() throws {
    var initiator = Handshake(alice, responder: bob.publicKey)
    _ = try initiator.writeInitiation(aliceEphemeral)
    let responder = Handshake(bob, responder: bob.publicKey)
    let key = SymmetricKey(data: vectors.keys.initiatorToResponder), message = vectors.data[0].message
    func decrypts(initiation: [UInt8]) -> Bool {
      var handshake = responder
      return (try? handshake.readInitiation(initiation)) != nil
    }
    func decrypts(response: [UInt8]) -> Bool {
      var handshake = initiator
      return (try? handshake.readResponse(response, aliceEphemeral)) != nil
    }
    func decrypts(message: [UInt8]) -> Bool {
      Session(sendKey: key, receiveKey: key, at: 0).receive(message) != .notDecrypted
    }
    /// Copies of a message, each with one bit changed: one copy for each bit after the type. X25519 ignores the top bit
    /// of an ephemeral key, so a change of that bit changes no DH result, only the hash.
    func changed(_ message: [UInt8]) -> [[UInt8]] {
      (8 ..< 8 * message.count).map { bit in
        var copy = message
        copy[bit / 8] ^= 1 << (bit % 8)
        return copy
      }
    }
    XCTAssertTrue(decrypts(initiation: vectors.initiation))
    XCTAssertTrue(decrypts(response: vectors.response))
    XCTAssertTrue(decrypts(message: message))
    XCTAssertEqual(changed(vectors.initiation).filter(decrypts(initiation:)), [])
    XCTAssertEqual(changed(vectors.response).filter(decrypts(response:)), [])
    XCTAssertEqual(changed(message).filter(decrypts(message:)), [])
  }

  func testAnInitiationWithAnotherPrologueCannotBeDecrypted() throws {
    let another = Data("portals-relay-e2ee/2".utf8)
    var initiator = Handshake(alice, responder: bob.publicKey, prologue: another)
    let initiation = try initiator.writeInitiation(aliceEphemeral)
    var responder = Handshake(bob, responder: bob.publicKey)
    XCTAssertNil(try? responder.readInitiation(initiation))
    responder = Handshake(bob, responder: bob.publicKey, prologue: another)
    XCTAssertNotNil(try? responder.readInitiation(initiation))
    responder = Handshake(bob, responder: bob.publicKey, prologue: another)
    XCTAssertNil(try? responder.readInitiation(vectors.initiation))
  }

  func testOnlyTheOneTextOfACanonicalKeyIsRead() throws {
    XCTAssertFalse(vectors.refusedKeyTexts.isEmpty)
    for refused in vectors.refusedKeyTexts {
      XCTAssertNil(KeyText.read(refused.text), "the text was read: \(refused.why)")
    }
    let text = vectors.initiator.staticPublicInLink
    XCTAssertTrue(text.contains("K"))
    let others = ["", text + "A", text + "\n", " " + text, text.replacingOccurrences(of: "K", with: "\u{212A}")]
    for other in others { XCTAssertNil(KeyText.read(other), "the text was read: \(other.debugDescription)") }

    XCTAssertFalse(vectors.acceptedKeyTexts.isEmpty)
    for accepted in vectors.acceptedKeyTexts {
      let key = KeyText.read(accepted.text)
      XCTAssertEqual(key.map { [UInt8]($0.rawRepresentation) }, accepted.key, accepted.note)
      XCTAssertEqual(key.map(KeyText.write), accepted.text, accepted.note)
    }
  }

  /// Every comparison of keys compares all of their bytes.
  func testKeysThatDifferInOneByteAreDifferentKeys() throws {
    // 2^255 - 19 is not canonical. With one of the bytes 1 to 30 lower, the key is below it, and is canonical.
    for at in 1 ... 30 {
      var bytes = [0xED] + [UInt8](repeating: 0xFF, count: 30) + [0x7F]
      bytes[at] = 0xFE
      let text = KeyText.write(try PublicKey(rawRepresentation: bytes))
      XCTAssertEqual(KeyText.read(text).map { [UInt8]($0.rawRepresentation) }, bytes, "byte \(at) is fe")
    }

    for at in 0 ... 31 {
      // Two keys that differ only in this byte, from each other and from bob's own key.
      let keys = try [1, 2].map { (change: UInt8) in
        var bytes = [UInt8](bob.publicKey.rawRepresentation)
        bytes[at] ^= change
        return try PublicKey(rawRepresentation: bytes)
      }
      let sides = keys.map { RemoteSide(address: "alice", key: $0) }
      XCTAssertNotEqual(sides[0], sides[1], "byte \(at) differs")
      // Each of them gets its own initiation. A second one to the same remote side would wait for a second.
      let sessions = E2EESessions(privateKey: bob, now: { 0 })
      XCTAssertEqual(sides.map { sessions.send([1], to: $0).count }, [1, 1], "byte \(at) differs")

      // Whoever has bob's private key can write an initiation with any static key.
      var writer = Handshake(bob, responder: bob.publicKey), reader = writer
      let e = aliceEphemeral.publicKey.rawRepresentation
      writer.mixHash(e)
      try writer.mixKey(aliceEphemeral.sharedSecretFromKeyAgreement(with: bob.publicKey))  // es
      let s = try writer.encryptAndHash(keys[0].rawRepresentation)
      try writer.mixKey(bob.sharedSecretFromKeyAgreement(with: keys[0]))  // ss
      let decrypted = try? reader.readInitiation([PayloadType.initiation] + e + s + writer.encryptAndHash(Data()))
      XCTAssertEqual(decrypted?.initiator.rawRepresentation, keys[0].rawRepresentation, "byte \(at) differs")
    }
  }

  /// Only a static key must be canonical. An ephemeral key can be written with its top bit set, or as a number that is
  /// not below 2^255 - 19. CryptoKit does not write such a key, so these messages are only read.
  func testEachHandshakeMessageThatIsAcceptedIsDecrypted() throws {
    XCTAssertFalse(vectors.acceptedInitiations.isEmpty)
    for accepted in vectors.acceptedInitiations {
      var handshake = Handshake(bob, responder: bob.publicKey)
      let initiator = try? handshake.readInitiation(accepted.message).initiator
      XCTAssertEqual(initiator.map { [UInt8]($0.rawRepresentation) }, accepted.initiatorStatic, accepted.note)
      let sessions = E2EESessions(privateKey: bob, now: { 0 })
      XCTAssertEqual(sessions.receive(accepted.message, from: "alice").count, 1, accepted.note)
    }
    XCTAssertFalse(vectors.acceptedResponses.isEmpty)
    for accepted in vectors.acceptedResponses {
      XCTAssertEqual(startedSessions().receive(accepted.message, from: "bob").count, 2, accepted.note)
    }
  }

  func testEachInitiationThatACheckRefusesIsRefused() throws {
    let checks: Set = ["zero", "canonical", "own", "authentication", "size"]
    XCTAssertEqual(checks.subtracting(vectors.refusedInitiations.compactMap(\.check)), [], "no initiation for a check")
    for refused in vectors.refusedInitiations {
      var handshake = Handshake(bob, responder: bob.publicKey)
      // The sessions check the size, so an initiation that is refused only for its size is accepted here.
      let isAccepted = (try? handshake.readInitiation(refused.message)) != nil
      XCTAssertEqual(isAccepted, refused.check == "size", refused.why)
      XCTAssertEqual(E2EESessions(privateKey: bob, now: { 0 }).receive(refused.message, from: "alice"), [], refused.why)
    }
    // CryptoKit throws instead of returning a DH result of 32 zero bytes, so the loop above does not show whether the
    // handshake refuses that result itself. This loop reads the same initiations with that result. It is the result of
    // es in some of them, and of ss in another.
    for refused in vectors.refusedInitiations where refused.check == "zero" {
      var handshake = Handshake(bob, responder: bob.publicKey)
      handshake.mixHash(refused.message[1 ..< 33])
      XCTAssertThrowsError(
        try {
          try handshake.mixKey(dhResult(bob, refused.message[1 ..< 33]))  // es
          try handshake.mixKey(dhResult(bob, handshake.decryptAndHash(refused.message[33 ..< 81])))  // ss
        }(), refused.why
      ) { XCTAssertTrue($0 is Rejected, "\($0): \(refused.why)") }
    }
  }

  func testEachResponseThatACheckRefusesIsRefused() throws {
    let checks: Set = ["zero", "authentication", "size"]
    XCTAssertEqual(checks.subtracting(vectors.refusedResponses.compactMap(\.check)), [], "no response for a check")
    var initiator = Handshake(alice, responder: bob.publicKey)
    _ = try initiator.writeInitiation(aliceEphemeral)
    for refused in vectors.refusedResponses {
      var handshake = initiator
      let isAccepted = (try? handshake.readResponse(refused.message, aliceEphemeral)) != nil
      XCTAssertEqual(isAccepted, refused.check == "size", refused.why)
      // The sessions refuse it too, and the right response is still accepted after it.
      let sessions = startedSessions()
      XCTAssertEqual(sessions.receive(refused.message, from: "bob"), [], refused.why)
      XCTAssertEqual(sessions.receive(vectors.response, from: "bob").count, 2, "after this response: \(refused.why)")
    }
    // The results of both ee and se are 32 zero bytes, and the handshake refuses each of them itself.
    for refused in vectors.refusedResponses where refused.check == "zero" {
      for own in [aliceEphemeral!, alice!] {
        var handshake = initiator
        handshake.mixHash(refused.message[1 ..< 33])
        XCTAssertThrowsError(try handshake.mixKey(dhResult(own, refused.message[1 ..< 33])), refused.why) {
          XCTAssertTrue($0 is Rejected, "\($0): \(refused.why)")
        }
      }
    }
  }

  /// Every payload that is dropped here is valid except for its type or its size. The handshake messages that are too
  /// long are encrypted correctly: their handshake payload has one byte.
  func testAPayloadOfAnotherTypeOrSizeIsDropped() throws {
    var time = 0
    let aliceSessions = E2EESessions(privateKey: alice, ephemeralKey: { self.aliceEphemeral }, now: { time })
    let bobSessions = E2EESessions(privateKey: bob, ephemeralKey: { self.bobEphemeral }, now: { time })
    let toBob = RemoteSide(address: "bob", key: bob.publicKey)
    /// The payload with each first byte that is not a type.
    func otherTypes(_ payload: [UInt8]) -> [[UInt8]] { ([0] + Array(5 ... 255)).map { [$0] + payload.dropFirst() } }

    XCTAssertEqual(aliceSessions.send([1], to: toBob), [.payload(vectors.initiation, to: "bob")])
    var initiator = Handshake(alice, responder: bob.publicKey)
    let longInitiation = try initiator.writeInitiation(aliceEphemeral, payload: Data([0]))
    XCTAssertEqual(longInitiation.count, 98)
    for payload in otherTypes(vectors.initiation) + [vectors.initiation.dropLast(), longInitiation] {
      XCTAssertEqual(bobSessions.receive(payload, from: "alice"), [], "type \(payload[0]), \(payload.count) bytes")
    }

    XCTAssertEqual(bobSessions.receive(vectors.initiation, from: "alice"), [.payload(vectors.response, to: "alice")])
    var responder = Handshake(bob, responder: bob.publicKey)
    let decrypted = try responder.readInitiation(vectors.initiation)
    let longResponse = try responder.writeResponse(bobEphemeral, to: decrypted, payload: Data([0]))
    XCTAssertEqual(longResponse.count, 50)
    for payload in otherTypes(vectors.response) + [vectors.response.dropLast(), longResponse] {
      XCTAssertEqual(aliceSessions.receive(payload, from: "bob"), [], "type \(payload[0]), \(payload.count) bytes")
    }

    let session = Session(
      sendKey: SymmetricKey(data: vectors.keys.initiatorToResponder),
      receiveKey: SymmetricKey(data: vectors.keys.responderToInitiator), at: 0)
    let empty = try session.encrypt([]), frame = try session.encrypt([2])
    XCTAssertEqual(
      aliceSessions.receive(vectors.response, from: "bob"), [.payload(empty, to: "bob"), .state(for: toBob)])
    for payload in otherTypes(empty) + [empty.dropLast()] {
      XCTAssertEqual(bobSessions.receive(payload, from: "alice"), [], "type \(payload[0]), \(payload.count) bytes")
    }
    let toAlice = RemoteSide(address: "alice", key: alice.publicKey)
    XCTAssertEqual(bobSessions.receive(empty, from: "alice"), [.state(for: toAlice)])

    // A report that no session exists makes the next frame start a handshake.
    time = 1_000
    for payload in otherTypes([PayloadType.noSession]) + [[], [PayloadType.noSession, 0]] {
      XCTAssertEqual(aliceSessions.receive(payload, from: "bob"), [], "\(payload)")
    }
    XCTAssertEqual(aliceSessions.send([2], to: toBob), [.payload(frame, to: "bob")])
    XCTAssertEqual(aliceSessions.receive([PayloadType.noSession], from: "bob"), [])
    XCTAssertEqual(aliceSessions.send([3], to: toBob).count, 2)
  }

  /// The sender of a message that cannot be decrypted gets a report. Nothing is sent for a message that is dropped
  /// without being decrypted: one that is too short, or that has the counter 2^64 - 1.
  func testEachDataMessageThatIsRefusedReturnsNoFrame() throws {
    // The message with that counter is encrypted correctly, so only its counter shows that it must be dropped.
    let lastCounter = [UInt8](repeating: 0xFF, count: 8), key = SymmetricKey(data: vectors.keys.responderToInitiator)
    let last = try XCTUnwrap(vectors.refusedData.first { $0.message.dropFirst().starts(with: lastCounter) }).message
    XCTAssertEqual(Session(sendKey: key, receiveKey: key, at: 0).receive(last), .accepted(Array("portals".utf8)))

    var time = 0
    let aliceSessions = E2EESessions(privateKey: alice, ephemeralKey: { self.aliceEphemeral }, now: { time })
    let bobSessions = E2EESessions(privateKey: bob, ephemeralKey: { self.bobEphemeral }, now: { time })
    let toBob = RemoteSide(address: "bob", key: bob.publicKey)
    _ = aliceSessions.send([], to: toBob)
    XCTAssertEqual(bobSessions.receive(vectors.initiation, from: "alice"), [.payload(vectors.response, to: "alice")])
    XCTAssertEqual(aliceSessions.receive(vectors.response, from: "bob").count, 2)
    for refused in vectors.refusedData {
      time += 1_000  // an address gets at most one report a second
      let (receiver, sender) = refused.from == "responder" ? (aliceSessions, "bob") : (bobSessions, "alice")
      let report = E2EESessions.Output.payload([PayloadType.noSession], to: sender)
      let outputs = refused.check == "authentication" ? [report] : []
      XCTAssertEqual(receiver.receive(refused.message, from: sender), outputs, refused.why)
    }
    // Every other counter is accepted, also 2^56 - 1 and 2^64 - 2, which differ from it in only one byte.
    for counter in [0x00FF_FFFF_FFFF_FFFF, UInt64.max - 1] {
      XCTAssertEqual(aliceSessions.receive(try dataMessage(counter, [7], key), from: "bob"), [.frame([7], from: toBob)])
    }
  }

  func testEverySequenceOfTheMemoryHasItsResults() throws {
    let key = SymmetricKey(data: vectors.memory.key)
    let steps = vectors.memory.sequences.flatMap(\.steps)
    XCTAssertEqual(Set(steps.map(\.result)), ["accepted", "dropped", "not opened"])
    for sequence in vectors.memory.sequences {
      let session = Session(sendKey: key, receiveKey: key, at: 0)
      for step in sequence.steps {
        var message = try dataMessage(step.counter, vectors.memory.frame, key)
        if step.result == "not opened" { message[message.count - 1] ^= 1 }
        XCTAssertEqual(message, step.message, "counter \(step.counter)")
        let results: [String: Session.Arrival] = [
          "accepted": .accepted(vectors.memory.frame), "dropped": .dropped, "not opened": .notDecrypted,
        ]
        XCTAssertEqual(session.receive(step.message), results[step.result], "counter \(step.counter), \(sequence.note)")
      }
    }
  }

  func testTheMemoryAcceptsEachCounterOnceAndHoldsThe63BelowTheHighest() throws {
    let key = SymmetricKey(size: .bits256)
    typealias Step = (counter: UInt64, accepted: Bool, note: String)
    let first: [Step] = [
      (0, true, "the first message, with the counter 0"),
      (0, false, "the counter repeats"),
      (5, true, "5 above the highest"),
      (0, false, "it was accepted before the highest grew"),
      (70, true, "65 above the highest"),
      (7, true, "63 below the highest: the lowest that is remembered"),
      (7, false, "the lowest one repeats"),
      (6, false, "64 below the highest: not remembered, although it was not accepted before"),
      (134, true, "64 above the highest: the memory holds only this one"),
      (133, true, "it was not accepted before"),
      (71, true, "it was not accepted before"),
      (134, false, "the highest repeats"),
    ]
    let second: [Step] = [
      (7, true, "the first message, with the counter 7"),
      (7 + (1 << 32), true, "exactly 2^32 above the highest"),
      (7 + (1 << 32), false, "the highest repeats"),
      (7, false, "2^32 below the highest: not remembered"),
      (6, false, "2^32 + 1 below the highest: not remembered, although it was not accepted before"),
      (7 + (1 << 32) - 63, true, "63 below the highest: the lowest that is remembered"),
      (7 + (1 << 32) - 64, false, "64 below the highest: not remembered"),
    ]
    for steps in [first, second] {
      let session = Session(sendKey: key, receiveKey: key, at: 0)
      for step in steps {
        XCTAssertEqual(
          session.receive(try dataMessage(step.counter, [7], key)), step.accepted ? .accepted([7]) : .dropped,
          "counter \(step.counter): \(step.note)")
      }
    }
  }

  func testADataMessageThatCannotBeDecryptedDoesNotChangeTheMemory() throws {
    let key = SymmetricKey(size: .bits256), session = Session(sendKey: key, receiveKey: key, at: 0)
    XCTAssertEqual(session.receive(try dataMessage(5, [7], key)), .accepted([7]))
    let farAhead = try dataMessage(1_000, [7], key)
    XCTAssertEqual(session.receive(farAhead.dropLast() + [farAhead.last! ^ 1]), .notDecrypted)
    XCTAssertEqual(session.receive(try dataMessage(5, [7], key)), .dropped)
    XCTAssertEqual(session.receive(try dataMessage(4, [7], key)), .accepted([7]))
    XCTAssertEqual(session.receive(farAhead), .accepted([7]))
  }

  /// Both initializers of `E2EESessions` have this default clock.
  func testTheDefaultClockReturnsTheWallClockTimeInMilliseconds() throws {
    func milliseconds() -> Int { Int(Date().timeIntervalSince1970 * 1_000) }
    for sessions in [E2EESessions(privateKey: bob), try XCTUnwrap(E2EESessions(privateKey: bob, maxDataMessages: 1))] {
      let earliest = milliseconds(), time = sessions.wallClock()
      XCTAssertGreaterThanOrEqual(time, earliest)
      XCTAssertLessThanOrEqual(time, milliseconds())
    }
  }

  /// Alice's sessions, after they have sent the initiation of the test cases to bob.
  private func startedSessions() -> E2EESessions {
    let sessions = E2EESessions(privateKey: alice, ephemeralKey: { self.aliceEphemeral }, now: { 0 })
    let outputs = sessions.send([1], to: RemoteSide(address: "bob", key: bob.publicKey))
    XCTAssertEqual(outputs, [.payload(vectors.initiation, to: "bob")])
    return sessions
  }

  /// The result of a key agreement: 32 zero bytes where CryptoKit throws, which it does for a key of low order.
  private func dhResult(_ own: PrivateKey, _ key: some ContiguousBytes) -> [UInt8] {
    let result = try? own.sharedSecretFromKeyAgreement(with: PublicKey(rawRepresentation: key))
    return result?.withUnsafeBytes { Array($0) } ?? [UInt8](repeating: 0, count: 32)
  }

  private func dataMessage(_ counter: UInt64, _ frame: [UInt8], _ key: SymmetricKey) throws -> [UInt8] {
    try Session(sendKey: key, receiveKey: key, at: 0, sent: counter).encrypt(frame)
  }
}
