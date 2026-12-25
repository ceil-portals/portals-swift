// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation

/// One of the sides that this side exchanges frames with: the address that payloads are sent to, and the public key
/// that identifies the side. Two remote sides with one address and different keys are separate.
public struct RemoteSide: Hashable, Sendable {
  public let address: String
  public let key: Curve25519.KeyAgreement.PublicKey

  public init(address: String, key: Curve25519.KeyAgreement.PublicKey) {
    self.address = address
    self.key = key
  }

  public static func == (lhs: RemoteSide, rhs: RemoteSide) -> Bool {
    lhs.address == rhs.address && lhs.key.rawRepresentation == rhs.key.rawRepresentation
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(address)
    hasher.combine(key.rawRepresentation)
  }
}

/// The limits of the sessions. All times are in milliseconds.
private enum Limit {
  /// The number of remote sides that are held. One more replaces the one that was used longest ago.
  static let remoteSides = 256
  /// The number of remote sides that are held for one address. One more replaces the one that was used longest ago at
  /// that address.
  static let remoteSidesPerAddress = 4
  /// The number of unconfirmed sessions that are held: sessions of handshakes that another side started, before its
  /// first data message arrives. An address has at most one. One more session replaces the oldest.
  static let unconfirmed = 64
  /// The time after which an unconfirmed session is forgotten.
  static let unconfirmedAge = 30_000
  /// The time after which a handshake that this side started is forgotten if no response arrives.
  static let startedAge = 30_000
  /// The minimum time between two initiations to one remote side.
  static let initiationInterval = 1_000
  /// The minimum time between two payloads to one address that report that there is no session.
  static let noSessionInterval = 1_000
  /// The number of addresses that such a payload is sent to within `noSessionInterval`.
  static let noSessionAddresses = 64
  /// The time without a data message from a remote side after which a frame to it starts a handshake. The time is
  /// counted while this side sends data messages to the remote side. It starts again after a pause of the same length.
  static let silence = 5_000
  /// The age after which a session is replaced: a frame that is sent under an older one starts a handshake.
  static let renewalAge = 3_600_000
  /// The age after which a session is forgotten.
  static let sessionAge = 7_200_000
}

/// The sessions of one side, for an ether whose payloads pass through a relay. Frames are encrypted before they are
/// sent and decrypted when they arrive, so the relay cannot read, change or forge a frame.
///
/// The ether calls `send` with each frame that the core sends, and `receive` with each payload that arrives. Both
/// return the outputs of that input, and the ether must handle them in order. A frame that is sent while there is no
/// session is dropped, and starts a handshake. The core resends it.
///
/// The methods are synchronous and use no lock: use an object from one thread or one actor at a time. The sessions are
/// held in memory only, and are forgotten when the object is released. All of their keys, and those of a handshake that
/// waits for its response, are values of CryptoKit's key types, so they are released with it.
///
/// Nothing runs on a timer: what has reached its age is forgotten at the next call of `send` or `receive`, and its keys
/// stay in memory until then. To have it forgotten on time, call `receive` with an empty payload on a timer.
public final class E2EESessions {
  /// An output of `send` or `receive`.
  public enum Output: Equatable, Sendable {
    /// A payload to send to an address.
    case payload([UInt8], to: String)
    /// A frame for the core, and the remote side of the session under which it was decrypted.
    case frame([UInt8], from: RemoteSide)
    /// A request that the core resends what a remote side has not acknowledged. A session with that remote side has
    /// begun, and frames that the core sent before it may have been dropped.
    case state(for: RemoteSide)
  }

  private let privateKey: PrivateKey, publicKey: PublicKey
  private let ephemeralKey: () -> PrivateKey
  let wallClock: () -> Int
  /// The number of data messages that this side sends under one session: 2^32, or the lower number of the application.
  private var maxDataMessages = 1 << 32
  /// The time of the current input: the time that passed from one input to the next, added up. An input for which the
  /// clock returns an earlier time adds nothing, so a clock that is set back delays nothing.
  private var now = 0
  /// The time that the clock returned for the last input.
  private var last = 0
  /// The remote sides, in the order of their last use.
  private var remoteSides: [RemoteSideSessions] = []
  /// The unconfirmed sessions, in the order in which they were made.
  private var unconfirmed: [Unconfirmed] = []
  /// The time of the last `noSession` payload to each address.
  private var noSessionSent: [String: Int] = [:]

  /// Creates the object without a session.
  ///
  /// - Parameters:
  ///   - privateKey: This side's static private key. The remote sides identify this side by its public key.
  ///   - ephemeralKey: Called for each handshake. It must return a new private key every time. The default returns a
  ///     random key. Pass another function only in tests.
  ///   - now: Returns the wall-clock time in milliseconds. The default returns the time of the system.
  public init(
    privateKey: Curve25519.KeyAgreement.PrivateKey,
    ephemeralKey: @escaping () -> Curve25519.KeyAgreement.PrivateKey = { .init() },
    now: @escaping () -> Int = { Int(Date().timeIntervalSince1970 * 1_000) }
  ) {
    self.privateKey = privateKey
    publicKey = privateKey.publicKey
    self.ephemeralKey = ephemeralKey
    wallClock = now
  }

  /// Creates the object without a session, with a lower limit of data messages. The other parameters are those of
  /// `init(privateKey:ephemeralKey:now:)`.
  ///
  /// - Parameter maxDataMessages: The maximum number of data messages that this side sends under one session, from 1 to
  ///   the default, 2^32. The next frame is dropped, and starts a handshake. The empty data message that completes a
  ///   handshake of this side counts too: with 1, no frame is sent in a session that this side started.
  /// - Returns: The object, or nil if the number is not from 1 to 2^32.
  public convenience init?(
    privateKey: Curve25519.KeyAgreement.PrivateKey, maxDataMessages: Int,
    ephemeralKey: @escaping () -> Curve25519.KeyAgreement.PrivateKey = { .init() },
    now: @escaping () -> Int = { Int(Date().timeIntervalSince1970 * 1_000) }
  ) {
    self.init(privateKey: privateKey, ephemeralKey: ephemeralKey, now: now)
    guard (1 ... self.maxDataMessages).contains(maxDataMessages) else { return nil }
    self.maxDataMessages = maxDataMessages
  }

  /// Encrypts a frame that the core sends to a remote side. If there is no session, or if the session must be replaced,
  /// this also starts a handshake.
  ///
  /// The frame is dropped if there is no session, or if it is larger than 65,510 bytes. It is also dropped if the key
  /// of the remote side is not canonical, if it is this side's own key, or if no handshake is possible with it.
  ///
  /// - Returns: The payloads to send, in order. The array is empty if the frame is dropped and no handshake message is
  ///   sent for it.
  public func send(_ frame: [UInt8], to remoteSide: RemoteSide) -> [Output] {
    begin()
    // The data message of the largest frame has 65,535 bytes.
    guard frame.count <= 65_510, remoteSide.key.isCanonical,
      remoteSide.key.rawRepresentation != publicKey.rawRepresentation
    else { return [] }
    let side = sessions(with: remoteSide)
    var outputs: [Output] = [], needsHandshake = true
    if let current = side.current, current.sent < maxDataMessages, let message = try? current.encrypt(frame) {
      outputs.append(.payload(message, to: remoteSide.address))
      side.countSilence(now)
      needsHandshake = current.isDoubted || now - current.at > Limit.renewalAge
    }
    if needsHandshake, now >= side.nextInitiation {
      guard let started = side.started ?? start(remoteSide.key) else { return outputs }
      side.started = started
      side.nextInitiation = now + Limit.initiationInterval
      outputs.append(.payload(started.initiation, to: remoteSide.address))
    }
    use(side)
    return outputs
  }

  /// Reads a payload that arrived. A payload that cannot be read is dropped.
  ///
  /// - Parameter address: The address of the sender, as reported by the relay. Only the key of a session identifies a
  ///   remote side, so the address does not have to be authenticated.
  /// - Returns: The payloads to send, a frame for the core, and a request for the core's state, in order. The array is
  ///   empty if there is nothing to do.
  public func receive(_ payload: [UInt8], from address: String) -> [Output] {
    begin()
    switch (payload.first, payload.count) {
    case (PayloadType.initiation, 97): return initiationArrived(payload, from: address)
    case (PayloadType.response, 49): return responseArrived(payload, from: address)
    // The counter 2^64 - 1 is never sent.
    case (PayloadType.data, 25...) where payload[1 ..< 9].contains(where: { $0 != 0xFF }):
      return dataMessageArrived(payload, from: address)
    case (PayloadType.noSession, 1):
      // Anyone can send this payload, so the session is not forgotten. It is used until another one is confirmed.
      for side in remoteSides where side.remoteSide.address == address { side.current?.isDoubted = true }
      return []
    default: return []
    }
  }

  /// Begins an input: sets its time, and forgets everything that has reached its age.
  private func begin() {
    let time = wallClock()
    now += max(0, time - last)
    last = time
    for side in remoteSides {
      if let current = side.current, now - current.at > Limit.sessionAge { side.current = nil }
      side.previous.removeAll { now - $0.at > Limit.sessionAge }
      if let started = side.started, now - started.at >= Limit.startedAge { side.started = nil }
    }
    remoteSides.removeAll { $0.current == nil && $0.previous.isEmpty && $0.started == nil }
    unconfirmed.removeAll { now - $0.session.at >= Limit.unconfirmedAge }
    noSessionSent = noSessionSent.filter { now - $0.value < Limit.noSessionInterval }
  }

  /// Responds to an initiation. The same initiation again gets the same response.
  private func initiationArrived(_ initiation: [UInt8], from address: String) -> [Output] {
    if let same = unconfirmed.first(where: { $0.remoteSide.address == address && $0.initiation == initiation }) {
      return [.payload(same.response, to: address)]
    }
    var handshake = Handshake(privateKey, responder: publicKey)
    guard let decrypted = try? handshake.readInitiation(initiation),
      let response = try? handshake.writeResponse(ephemeralKey(), to: decrypted)
    else { return [] }
    let keys = handshake.split()
    unconfirmed.removeAll { $0.remoteSide.address == address }
    unconfirmed.append(
      Unconfirmed(
        remoteSide: RemoteSide(address: address, key: decrypted.initiator), initiation: initiation, response: response,
        session: Session(sendKey: keys.toInitiator, receiveKey: keys.toResponder, at: now)))
    if unconfirmed.count > Limit.unconfirmed { unconfirmed.removeFirst() }
    return [.payload(response, to: address)]
  }

  /// Completes a handshake that this side started. An empty frame confirms the session to the responder.
  private func responseArrived(_ response: [UInt8], from address: String) -> [Output] {
    for side in remoteSides where side.remoteSide.address == address {
      guard let started = side.started else { continue }
      var handshake = started.handshake
      guard (try? handshake.readResponse(response, started.ephemeral)) != nil else { continue }
      let keys = handshake.split()
      let session = Session(sendKey: keys.toResponder, receiveKey: keys.toInitiator, at: now)
      guard let message = try? session.encrypt([]) else { continue }
      side.started = nil
      side.confirm(session)
      side.countSilence(now)
      return [.payload(message, to: address), .state(for: side.remoteSide)]
    }
    return []
  }

  /// Decrypts a data message under a session with a remote side at the address, or under the unconfirmed session of the
  /// address, which it confirms. For a message that cannot be decrypted under any of them, returns a `noSession`
  /// payload, within its limits.
  private func dataMessageArrived(_ message: [UInt8], from address: String) -> [Output] {
    for side in remoteSides where side.remoteSide.address == address {
      for session in [side.current].compactMap({ $0 }) + side.previous {
        switch session.receive(message) {
        case .notDecrypted: continue
        case .dropped: return []
        case .accepted(let frame): return accepted(frame, from: side)
        }
      }
    }
    if let index = unconfirmed.firstIndex(where: { $0.remoteSide.address == address }),
      case .accepted(let frame) = unconfirmed[index].session.receive(message)
    {
      let confirmed = unconfirmed.remove(at: index), side = sessions(with: confirmed.remoteSide)
      side.confirm(confirmed.session)
      return accepted(frame, from: side) + [.state(for: side.remoteSide)]
    }
    guard noSessionSent[address] == nil, noSessionSent.count < Limit.noSessionAddresses else { return [] }
    noSessionSent[address] = now
    return [.payload([PayloadType.noSession], to: address)]
  }

  /// Marks a remote side as used and as not silent, and returns the frame of its data message for the core. An empty
  /// frame only confirms a session.
  private func accepted(_ frame: [UInt8], from side: RemoteSideSessions) -> [Output] {
    side.silentSince = nil
    use(side)
    return frame.isEmpty ? [] : [.frame(frame, from: side.remoteSide)]
  }

  /// Returns the entry of a remote side in the table, or an empty entry, which `use` adds to the table.
  private func sessions(with remoteSide: RemoteSide) -> RemoteSideSessions {
    remoteSides.first { $0.remoteSide == remoteSide } ?? RemoteSideSessions(remoteSide)
  }

  /// Marks a remote side as used. If that exceeds a limit, the one that was used longest ago is forgotten.
  private func use(_ side: RemoteSideSessions) {
    remoteSides.removeAll { $0 === side }
    remoteSides.append(side)
    let sameAddress = remoteSides.filter { $0.remoteSide.address == side.remoteSide.address }
    if sameAddress.count > Limit.remoteSidesPerAddress { remoteSides.removeAll { $0 === sameAddress[0] } }
    if remoteSides.count > Limit.remoteSides { remoteSides.removeFirst() }
  }

  /// Starts a handshake. Returns nil if no initiation can be written to the key, because a DH result is zero.
  private func start(_ key: PublicKey) -> Started? {
    let ephemeral = ephemeralKey()
    var handshake = Handshake(privateKey, responder: key)
    guard let initiation = try? handshake.writeInitiation(ephemeral) else { return nil }
    return Started(initiation: initiation, handshake: handshake, ephemeral: ephemeral, at: now)
  }
}

/// The sessions with one remote side. All of them are confirmed: a decrypted message has proved that the remote side
/// has the keys.
private final class RemoteSideSessions {
  let remoteSide: RemoteSide
  /// The session that frames are sent under.
  var current: Session?
  /// The two sessions that `current` replaced last, the newer one first. They only decrypt data messages. After both
  /// sides have started a handshake at the same time, each one can send under a session that is a previous one for the
  /// other.
  var previous: [Session] = []
  /// The handshake that this side started, while it waits for the response.
  var started: Started?
  /// The earliest time for the next initiation.
  var nextInitiation = 0
  /// The time from which the silence of the remote side is counted, or nil if it is not counted.
  var silentSince: Int?
  /// The time of the last data message that was sent.
  private var sentAt = 0

  init(_ remoteSide: RemoteSide) {
    self.remoteSide = remoteSide
  }

  /// Makes a session the current one. If there is no current one, the previous sessions stay.
  func confirm(_ session: Session) {
    if let current { previous = [current] + previous.prefix(1) }
    current = session
    silentSince = nil
  }

  /// Counts the silence of the remote side when a data message is sent. The count starts again after a pause, because
  /// the last message of an exchange often gets no response.
  func countSilence(_ now: Int) {
    let since = now - sentAt < Limit.silence ? silentSince ?? now : now
    if now - since >= Limit.silence { current?.isDoubted = true }
    silentSince = since
    sentAt = now
  }
}

/// A handshake that this side started.
private struct Started {
  let initiation: [UInt8], handshake: Handshake, ephemeral: PrivateKey, at: Int
}

/// The session of a handshake that another side started. An initiation can be a copy of an earlier one, and whoever has
/// this side's private key can write one with any static key. Only a data message proves that the initiator has the
/// keys of the session. Until it arrives, there is no remote side, and nothing is sent under the session.
private struct Unconfirmed {
  let remoteSide: RemoteSide, initiation: [UInt8], response: [UInt8], session: Session
}
