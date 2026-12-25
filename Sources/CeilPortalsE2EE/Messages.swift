// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation

typealias PrivateKey = Curve25519.KeyAgreement.PrivateKey
typealias PublicKey = Curve25519.KeyAgreement.PublicKey

/// The first byte of a payload, which is its type. A payload with another first byte, or with a size that its type does
/// not allow, is dropped.
enum PayloadType {
  /// The first message of a handshake, 97 bytes: the type, the initiator's ephemeral public key (32), its static public
  /// key, encrypted (48), and an empty handshake payload, encrypted (16).
  static let initiation: UInt8 = 1
  /// The second message of a handshake, 49 bytes: the type, the responder's ephemeral public key (32), and an empty
  /// handshake payload, encrypted (16).
  static let response: UInt8 = 2
  /// A data message, 25 bytes and the frame: the type, the counter as 64 bits, big-endian, and the frame, encrypted.
  static let data: UInt8 = 3
  /// A report that a data message could not be decrypted under any of the sender's sessions, 1 byte: the type. It is
  /// not authenticated.
  static let noSession: UInt8 = 4
}

/// Thrown for a DH result and for a static key that the handshake does not accept.
struct Rejected: Error {}

/// A handshake: the pattern IK of the Noise Protocol Framework, revision 34. `mixHash`, `mixKey`, `encryptAndHash`,
/// `decryptAndHash` and `split` are the framework's functions, and `es`, `ss`, `ee` and `se` are its names for the four
/// key agreements.
///
/// A handshake is a value. The sessions read a message on a copy, so a message that cannot be decrypted changes
/// nothing.
struct Handshake {
  static let name = "Noise_IK_25519_AESGCM_SHA256"
  static let prologue = Data("portals-relay-e2ee/1".utf8)

  /// The contents of a decrypted initiation.
  struct Initiation {
    let ephemeral, initiator: PublicKey, payload: Data
  }

  /// The hash of everything that both sides have sent. After the response, it is the handshake hash.
  private(set) var hash: Data
  private var chainingKey: SymmetricKey
  /// The key for the next text. Every key of this pattern encrypts one text, so the counter of its nonce is always 0.
  /// No text is encrypted before the first `mixKey`: until then, this is a random key that no side knows.
  private var key = SymmetricKey(size: .bits256)
  private let own: PrivateKey, responder: PublicKey

  /// Creates the state before the first message.
  ///
  /// - Parameters:
  ///   - own: The static private key of this side, which is the initiator or the responder.
  ///   - responder: The static public key of the responder. The initiator knows it before the handshake.
  init(_ own: PrivateKey, responder: PublicKey, prologue: Data = Handshake.prologue) {
    self.own = own
    self.responder = responder
    hash = Data(Self.name.utf8) + Data(count: 4)  // the name, 28 bytes, padded to the 32 bytes of a hash
    chainingKey = SymmetricKey(data: hash)
    mixHash(prologue)
    mixHash(responder.rawRepresentation)
  }

  /// Writes the initiation: `-> e, es, s, ss`. Throws if a DH result is zero, which depends on the responder's key
  /// only. The payload of every handshake message that the sessions send is empty.
  mutating func writeInitiation(_ ephemeral: PrivateKey, payload: Data = Data()) throws -> [UInt8] {
    let e = ephemeral.publicKey.rawRepresentation
    mixHash(e)
    try mixKey(ephemeral.sharedSecretFromKeyAgreement(with: responder))  // es
    let s = try encryptAndHash(own.publicKey.rawRepresentation)
    try mixKey(own.sharedSecretFromKeyAgreement(with: responder))  // ss
    return try [PayloadType.initiation] + e + s + encryptAndHash(payload)
  }

  /// Reads an initiation of at least 97 bytes. Throws if it cannot be decrypted, or if its static key is not canonical
  /// or is this side's own key.
  mutating func readInitiation(_ message: [UInt8]) throws -> Initiation {
    let ephemeral = try PublicKey(rawRepresentation: message[1 ..< 33])
    mixHash(message[1 ..< 33])
    try mixKey(own.sharedSecretFromKeyAgreement(with: ephemeral))  // es
    let initiator = try PublicKey(rawRepresentation: decryptAndHash(message[33 ..< 81]))
    try mixKey(own.sharedSecretFromKeyAgreement(with: initiator))  // ss
    let payload = try decryptAndHash(message[81...])
    guard initiator.isCanonical else { throw Rejected() }
    guard initiator.rawRepresentation != own.publicKey.rawRepresentation else { throw Rejected() }
    return Initiation(ephemeral: ephemeral, initiator: initiator, payload: payload)
  }

  /// Writes the response to an initiation that this handshake has read: `<- e, ee, se`.
  mutating func writeResponse(
    _ ephemeral: PrivateKey, to initiation: Initiation, payload: Data = Data()
  ) throws -> [UInt8] {
    let e = ephemeral.publicKey.rawRepresentation
    mixHash(e)
    try mixKey(ephemeral.sharedSecretFromKeyAgreement(with: initiation.ephemeral))  // ee
    try mixKey(ephemeral.sharedSecretFromKeyAgreement(with: initiation.initiator))  // se
    return try [PayloadType.response] + e + encryptAndHash(payload)
  }

  /// Reads a response of at least 49 bytes to the initiation that this handshake has written with the same ephemeral
  /// key, and returns its payload. Throws if the response cannot be decrypted.
  mutating func readResponse(_ message: [UInt8], _ ephemeral: PrivateKey) throws -> Data {
    let responderEphemeral = try PublicKey(rawRepresentation: message[1 ..< 33])
    mixHash(message[1 ..< 33])
    try mixKey(ephemeral.sharedSecretFromKeyAgreement(with: responderEphemeral))  // ee
    try mixKey(own.sharedSecretFromKeyAgreement(with: responderEphemeral))  // se
    return try decryptAndHash(message[33...])
  }

  /// Returns the two keys of the session, one for each direction. It is called after the response.
  func split() -> (toResponder: SymmetricKey, toInitiator: SymmetricKey) {
    hkdf(chainingKey, Data())
  }

  mutating func mixHash(_ data: some DataProtocol) {
    hash = Data(SHA256.hash(data: hash + data))
  }

  /// Mixes a DH result into the chaining key. Throws if the result is 32 zero bytes, which is the result of a public
  /// key of low order with every private key. CryptoKit throws for such a public key itself, and this does not rely on
  /// it.
  mutating func mixKey(_ result: some ContiguousBytes) throws {
    guard result.withUnsafeBytes({ $0.reduce(0, |) }) != 0 else { throw Rejected() }
    (chainingKey, key) = hkdf(chainingKey, result)
  }

  mutating func encryptAndHash(_ text: Data) throws -> Data {
    let encrypted = try key.encrypt(text, counter: 0, authenticating: hash)
    mixHash(encrypted)
    return encrypted
  }

  mutating func decryptAndHash(_ encrypted: ArraySlice<UInt8>) throws -> Data {
    let text = try key.decrypt(encrypted, counter: 0, authenticating: hash)
    mixHash(encrypted)
    return text
  }
}

/// The framework's HKDF with two outputs, over HMAC-SHA-256.
private func hkdf(_ chainingKey: SymmetricKey, _ input: some ContiguousBytes) -> (SymmetricKey, SymmetricKey) {
  var extract = HMAC<SHA256>(key: chainingKey)
  input.withUnsafeBytes { extract.update(data: $0) }
  let key = SymmetricKey(data: extract.finalize())
  let first = HMAC<SHA256>.authenticationCode(for: [UInt8(1)], using: key)
  var expand = HMAC<SHA256>(key: key)
  first.withUnsafeBytes { expand.update(data: $0) }
  expand.update(data: [UInt8(2)])
  return (SymmetricKey(data: first), SymmetricKey(data: expand.finalize()))
}

extension SymmetricKey {
  /// Encrypts a text with AES-256-GCM, and returns the ciphertext and the tag of 16 bytes.
  func encrypt(_ text: some DataProtocol, counter: UInt64, authenticating data: Data = Data()) throws -> Data {
    let box = try AES.GCM.seal(text, using: self, nonce: AES.GCM.Nonce(data: nonce(counter)), authenticating: data)
    return box.ciphertext + box.tag
  }

  /// Decrypts what `encrypt` returned for the same counter and data. Throws if any part differs.
  func decrypt(_ encrypted: some DataProtocol, counter: UInt64, authenticating data: Data = Data()) throws -> Data {
    let box = try AES.GCM.SealedBox(
      nonce: AES.GCM.Nonce(data: nonce(counter)), ciphertext: encrypted.dropLast(16), tag: encrypted.suffix(16))
    return try AES.GCM.open(box, using: self, authenticating: data)
  }
}

/// The framework's nonce for AES-GCM: four zero bytes, then the counter as 64 bits, big-endian.
private func nonce(_ counter: UInt64) -> [UInt8] {
  [0, 0, 0, 0] + withUnsafeBytes(of: counter.bigEndian, Array.init)
}

/// A session: two keys, two counters and the receiver's memory.
final class Session {
  /// The result of `receive`.
  enum Arrival: Equatable {
    /// The message was decrypted, and contains this frame.
    case accepted([UInt8])
    /// The message was decrypted, but so was an earlier message with the same counter, or the counter is too low for
    /// the memory.
    case dropped
    case notDecrypted
  }

  /// The time at which this side derived the keys.
  let at: Int
  /// Whether the remote side may have forgotten the session. Frames are still sent under it, and start a handshake.
  var isDoubted = false
  /// The number of data messages that this side has sent, which is the counter of the next one.
  private(set) var sent: UInt64
  private let sendKey, receiveKey: SymmetricKey
  /// The highest counter of a decrypted message, or 0 if there is none.
  private var highest: UInt64 = 0
  /// The memory: bit n is set if the message with the counter `highest - n` was decrypted.
  private var decrypted: UInt64 = 0

  init(sendKey: SymmetricKey, receiveKey: SymmetricKey, at: Int, sent: UInt64 = 0) {
    self.sendKey = sendKey
    self.receiveKey = receiveKey
    self.at = at
    self.sent = sent
  }

  /// Returns the next data message, with a frame. Its counter is never used again, because it is the nonce.
  func encrypt(_ frame: [UInt8]) throws -> [UInt8] {
    let counter = sent
    sent += 1
    return try [PayloadType.data] + nonce(counter)[4...] + sendKey.encrypt(frame, counter: counter)
  }

  /// Decrypts a data message of at least 25 bytes, and then compares its counter with the memory. The memory changes
  /// only for a message that is accepted.
  func receive(_ message: [UInt8]) -> Arrival {
    let counter = message[1 ..< 9].reduce(0) { $0 << 8 | UInt64($1) }
    guard let frame = try? receiveKey.decrypt(message[9...], counter: counter) else { return .notDecrypted }
    if counter > highest {
      decrypted <<= counter - highest  // no bit is left after a shift by 64 or more
      highest = counter
    }
    let bit: UInt64 = 1 << (highest - counter)  // 0 for a counter that is 64 or more below the highest
    guard bit != 0, decrypted & bit == 0 else { return .dropped }
    decrypted |= bit
    return .accepted([UInt8](frame))
  }
}
