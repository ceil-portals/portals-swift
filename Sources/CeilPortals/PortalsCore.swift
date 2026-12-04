// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CPortals
import Foundation

public struct PortalError: Error, Sendable, CustomStringConvertible {
  public let code: String     // denied, unknown, failed, gone, timeout
  public let message: String  // "" when none came

  public init(code: String, message: String = "") {
    self.code = code
    self.message = message
  }

  /// "gone: left", or the code alone.
  public var description: String { message.isEmpty ? code : "\(code): \(message)" }

  /// From the core: a code by its number, and a message as it came.
  init(_ code: portal_code, _ message: [UInt8]?) {
    self.init(code: codes[Int(code.rawValue)], message: String(decoding: message ?? [], as: UTF8.self))
  }
}

/// Who may enter a name of mine and call its actions. It is asked for every call into the name, entering first
/// (`@enter`), with what the medium says about the caller, empty when it says nothing, and the action called. A call
/// it answers false is answered `denied`. A name exposed with none lets nobody in.
public struct Allow {
  let asks: @MainActor (_ who: String, _ action: String) -> Bool

  public init(_ asks: @escaping @MainActor (_ who: String, _ action: String) -> Bool) {
    self.asks = asks
  }

  /// Lets everyone in, for a program that means to.
  public static var everyone: Allow { Allow { _, _ in true } }
}

/// An ether: it knows its medium and carries frames.
@MainActor public protocol PortalsEther: AnyObject {
  /// What the medium says about who is on the far side, such as the address of a connection. Empty when it says
  /// nothing.
  var who: String { get }
  /// The core starts using the ether. From now on every frame that arrives goes to `receive`, and `ended` is
  /// called once if the medium ends by itself, with the reason in plain words. Throws when the medium is not there.
  /// An empty frame handed to `receive` makes every connection on the ether say where it stands, also one with
  /// nothing to be confirmed: a medium that may have lost what was said hands one when it is back.
  func attach(
    receive: @escaping @MainActor @Sendable ([UInt8]) -> Void, ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws
  /// Carries one frame out. Called while the core is at work: it does not call back into the core before it returns.
  func send(_ frame: [UInt8])
  /// The core no longer uses the ether. What was sent before still leaves, then the medium is let go.
  func detach()
}

extension PortalsEther {
  public var who: String { "" }
}

/// A medium of many far sides, such as a listening socket, that names of mine are exposed over. Each far side
/// has an ether of its own.
@MainActor public protocol PortalsMedium: AnyObject {
  /// The core hosts over the medium. From now on a far side that sends a frame while its ether is not attached goes
  /// to `arrived`, with its ether and the frame, and `ended` is called once if the medium ends by itself, with the
  /// reason in plain words. Throws when the medium is not there.
  func host(
    arrived: @escaping @MainActor @Sendable (any PortalsEther, [UInt8]) -> Void,
    ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws
  /// The core no longer hosts over the medium.
  func unhost()
}

/// An action a visitor brings when it enters, for the host to call back. The payload and the result are values as
/// Foundation reads JSON.
public typealias VisitorAction = @MainActor (Any?) async throws -> Any?

/// An action exposed under a name: it is handed the payload and the visitor who called. The payload and the result
/// are values as Foundation reads JSON.
public typealias Action = @MainActor (Any?, Visitor) async throws -> Any?

// A table of actions is a type of its own and not a dictionary: a dictionary of functions handed over as one of
// another function type compiles, is cast when the program runs, and the cast stops the program.

/// The actions exposed under a name, each by its own name: what `expose` takes. Written in place it is a dictionary
/// literal, `["hello": { _, visitor in "hello" }]`. Kept in a variable it is `var actions: Actions = [:]`, filled by
/// name: `actions["hello"] = { _, visitor in "hello" }`.
public struct Actions: ExpressibleByDictionaryLiteral {
  private var table: [String: Action]

  public init(dictionaryLiteral elements: (String, Action)...) {
    table = Dictionary(uniqueKeysWithValues: elements)
  }

  /// The action under a name. Set to nil, the name has its action taken out.
  public subscript(name: String) -> Action? {
    get { table[name] }
    set { table[name] = newValue }
  }
}

/// The actions a visitor brings when it enters, each by its own name: what `enter` takes. Written and filled as
/// `Actions` is.
public struct VisitorActions: ExpressibleByDictionaryLiteral {
  private var table: [String: VisitorAction]

  public init(dictionaryLiteral elements: (String, VisitorAction)...) {
    table = Dictionary(uniqueKeysWithValues: elements)
  }

  /// The action under a name. Set to nil, the name has its action taken out.
  public subscript(name: String) -> VisitorAction? {
    get { table[name] }
    set { table[name] = newValue }
  }
}

/// The codes of portals.h, by their number.
private let codes = ["ok", "denied", "unknown", "failed", "gone", "timeout"]

/// The bytes of a piece of a frame, copied. nil when there is none.
private func copy(_ bytes: portal_bytes) -> [UInt8]? {
  bytes.at.map { Array(UnsafeBufferPointer(start: $0, count: bytes.length)) }
}

/// Bytes as the core takes them, while `use` runs. nil is none.
private func withBytes<T>(_ bytes: [UInt8]?, _ use: (portal_bytes) -> T) -> T {
  guard let bytes else { return use(portal_bytes(at: nil, length: 0)) }
  return bytes.withUnsafeBufferPointer { use(portal_bytes(at: $0.baseAddress, length: $0.count)) }
}

/// The C portals core, on the main actor. Swift holds a pointer to the core and never looks inside:
/// the limits it was built with are not the ones Swift sees in portals.h.
///
/// An ether is attached at the first `enter` over it, and detached once nothing of the core's stands on it. A name
/// of mine is exposed over a medium: the ether of a far side that arrives over it is attached for the frame it sent,
/// and stays attached from the frame that lets the far side in, while its visit stands. A far side that was let in
/// and is not heard from again before it has come in is let go once it is quiet.
@MainActor public final class PortalsCore {
  /// A call of mine that waits: its connection and its index. An `enter` waits under index 0.
  private struct Key: Hashable {
    let connection, index: UInt32
  }

  /// A name of mine that is exposed, and what it was exposed with.
  private struct Exposure {
    let medium: any PortalsMedium
    let allow: Allow?
    let actions: Actions
    let onOpen: (@MainActor (Visitor) -> Void)?
    let onClose: (@MainActor (Visitor, PortalError) -> Void)?
    let strings: [UnsafeMutablePointer<CChar>?]  // its description and its type, kept by the C core while it is exposed
  }

  private var core: UnsafeMutablePointer<portals_core>!
  /// The attached ethers, by the link the C core knows each by.
  private var ethers: [UInt32: any PortalsEther] = [:] { didSet { repeatWhileInUse() } }
  /// The names of mine that are exposed.
  private var exposed: [String: Exposure] = [:] { didSet { repeatWhileInUse() } }
  private var repeating: Task<Void, Never>?
  private var lastLink: UInt32 = 0
  /// What the medium says about the far side whose frame is being read: who `allow` is asked about.
  private var sender = ""
  private var hosts: [UInt32: HostSide] = [:]  // by connection
  private var visitors: [UInt32: Visitor] = [:]  // by connection
  private var waiting: [Key: (answer: CheckedContinuation<Any?, Error>, timer: Task<Void, Error>?)] = [:]
  /// Replies to calls of theirs that the core has not taken yet, in the order they were made.
  private var unsaid: [(ref: portal_ref, answer: Result<[UInt8]?, PortalError>)] = []
  private var names: [String: UnsafeMutablePointer<CChar>] = [:]  // the core does not copy a name it enters or exposes

  public init() {
    core = portals_new(
      Unmanaged.passUnretained(self).toOpaque(),
      { context, link, frame, length in
        let core = Unmanaged<PortalsCore>.fromOpaque(context!).takeUnretainedValue()
        let bytes = Array(UnsafeBufferPointer(start: frame, count: length))  // the buffer is the core's own
        MainActor.assumeIsolated { core.ethers[link]?.send(bytes) }
      },
      { context, call in
        // A call into a name of mine: the `allow` it was exposed with answers, and with none, nobody gets in.
        let core = Unmanaged<PortalsCore>.fromOpaque(context!).takeUnretainedValue()
        let name = String(decoding: copy(call!.pointee.ref.name) ?? [], as: UTF8.self)
        let action = String(decoding: copy(call!.pointee.method) ?? [], as: UTF8.self)
        return MainActor.assumeIsolated { core.exposed[name]?.allow?.asks(core.sender, action) ?? false }
      })
    if core == nil { fatalError("no memory for the portals core") }
  }

  deinit {
    portals_free(core)
    for name in names.values { free(name) }
    for exposure in exposed.values { exposure.strings.forEach { free($0) } }
  }

  /// Enters what another side exposes under `name`, over an ether, bringing `actions` for the host to call back.
  /// Throws `failed` for a name that is not an id and when every place of the core is taken, what the ether's
  /// `attach` throws, as it came, and a `PortalError` when it is not let in, or after `timeout`, when it leaves, so
  /// that nothing of it stays on the other side.
  public func enter(
    _ name: String, over ether: any PortalsEther, actions: VisitorActions = [:],
    timeout: Duration = .seconds(10), onClose: (@MainActor (PortalError) -> Void)? = nil
  ) async throws -> HostSide {
    let held = try hold(name)
    let link = try attach(ether)
    let connection = portal_enter(core, held, link)
    // An id fits a frame, so the core refuses one only when every place is taken.
    guard connection != 0 else {
      release()
      throw PortalError(
        code: "failed", message: "every place is taken: one core holds \(portals_built.connections) connections at once")
    }
    let host = HostSide(name: name, connection: connection, link: link, actions: actions, onClose: onClose, core: self)
    hosts[connection] = host
    do {
      _ = try await answer(Key(connection: connection, index: 0), within: timeout)
    } catch let error as PortalError where error.code == "timeout" {
      portal_leave(core, connection)
      end(connection, error, tell: false)
      throw error
    }
    return host
  }

  /// Exposes actions under a name, over a medium of many far sides: a far side that enters it is a visitor, and each
  /// call of theirs runs the action it names, handed the payload and the visitor. `allow` says who may enter and
  /// call: given none, nobody may, and the far side is answered `denied`. `type`, when given, says the type of what
  /// is exposed, such as `env`: `@describe` then answers with the type. `onOpen` is told when a visitor has come in,
  /// and `onClose` when one is gone by anything but a `close()` or `unexpose` of mine. A far side on any other ether
  /// the core has attached may enter it too. When the medium ends by itself, the name is taken back. Throws `failed`
  /// for a name that is exposed already or is not an id, and when every place is taken, and what the medium's `host`
  /// throws, as it came.
  public func expose(
    _ name: String, over medium: any PortalsMedium, description: String = "", type: String? = nil,
    allow: Allow? = nil, actions: Actions = [:], onOpen: (@MainActor (Visitor) -> Void)? = nil,
    onClose: (@MainActor (Visitor, PortalError) -> Void)? = nil
  ) throws {
    guard exposed[name] == nil else { throw PortalError(code: "failed", message: "\"\(name)\" is exposed already") }
    let held = try hold(name)
    let strings: [UnsafeMutablePointer<CChar>?] = [strdup(description), type.flatMap { strdup($0) }]
    // No actions on the C side: every call into the name comes to Swift as PORTAL_CALL. So the core refuses an id
    // only when every place is taken.
    let none = portal_actions(type: strings[1].map { UnsafePointer($0) }, actions: nil, count: 0, check: nil)
    guard portal_expose(core, held, strings[0], none, nil) else {
      strings.forEach { free($0) }
      throw PortalError(
        code: "failed", message: "every place is taken: one core exposes \(portals_built.exposed) names at once")
    }
    if !exposed.values.contains(where: { $0.medium === medium }) {
      let hosted = ObjectIdentifier(medium)
      do {
        try medium.host(
          arrived: { [weak self] ether, frame in self?.arrived(ether, frame) },
          ended: { [weak self] reason in self?.lost(hosted, PortalError(code: "gone", message: reason)) })
      } catch {
        portal_unexpose(core, held)
        strings.forEach { free($0) }
        throw error
      }
    }
    exposed[name] = Exposure(
      medium: medium, allow: allow, actions: actions, onOpen: onOpen, onClose: onClose, strings: strings)
  }

  /// Takes a name of mine back: its visitors get the ended frame, and are over with `gone`, which is not told. So
  /// does a far side that was let in and has not come in yet. Does nothing for a name that is not exposed.
  public func unexpose(_ name: String) {
    guard let exposure = exposed.removeValue(forKey: name) else { return }
    portal_unexpose(core, names[name])
    for visitor in visitors.values where visitor.name == name {
      end(visitor.connection, PortalError(code: "gone", message: "closed"), tell: false)
    }
    release()
    exposure.strings.forEach { free($0) }
    if !exposed.values.contains(where: { $0.medium === exposure.medium }) { exposure.medium.unhost() }
  }

  /// Drops an ether at once: every connection on it ends with `gone`, told to its `onClose` and thrown to an
  /// `enter` that waits, and the ether is detached. Does nothing for an ether that is not attached.
  public func detach(_ ether: any PortalsEther) {
    guard let link = ethers.first(where: { $0.value === ether })?.key else { return }
    drop(link, PortalError(code: "gone"))
  }

  func call(_ connection: UInt32, _ action: String, _ payload: Any?, within timeout: Duration?) async throws -> Any? {
    let body = try payload.map(pack)
    let index = withBytes(body) { body in action.withCString { portal_call(core, connection, $0, body) } }
    guard index != 0 else { throw PortalError(code: "failed", message: "the call could not be queued") }
    return try await answer(Key(connection: connection, index: index), within: timeout)
  }

  func leave(_ connection: UInt32) {
    guard hosts[connection] != nil || visitors[connection] != nil else { return }
    portal_leave(core, connection)
    portal_flush(core)
    end(connection, PortalError(code: "gone", message: "left"), tell: false)
  }

  /// While an ether is attached or a name is exposed, the core says again once a second what was not confirmed: an
  /// ether may lose a frame, and the first frame of an `enter` may leave before the medium is up. The replies not said
  /// yet are tried again with it. The same second is the clock by which the core counts how long each visitor has
  /// been quiet, and at each one the ether of a far side that has gone quiet before it came in is let go.
  private func repeatWhileInUse() {
    if ethers.isEmpty && exposed.isEmpty {
      repeating?.cancel()
      repeating = nil
    } else if repeating == nil {
      repeating = Task { [weak self] in
        while true {
          try? await Task.sleep(for: .seconds(1))
          guard let self, !Task.isCancelled else { return }
          portal_tick(core)
          sayUnsaid()
          portal_flush(core)
          release()
        }
      }
    }
  }

  /// The link of an ether, which is attached first when it is not. When its `attach` throws, nothing of it is kept.
  private func attach(_ ether: any PortalsEther) throws -> UInt32 {
    if let link = ethers.first(where: { $0.value === ether })?.key { return link }
    lastLink += 1
    let link = lastLink
    try ether.attach(
      receive: { [weak self] frame in self?.receive(frame, on: link) },
      ended: { [weak self] reason in self?.drop(link, PortalError(code: "gone", message: reason)) })
    ethers[link] = ether
    return link
  }

  /// A name as the core holds it, kept while the core lives. Throws `failed` for a name that is not an id: the core
  /// takes no other.
  private func hold(_ name: String) throws -> UnsafeMutablePointer<CChar> {
    guard withBytes(Array(name.utf8), portal_is_id) else {
      throw PortalError(
        code: "failed", message: "\"\(name)\" is not an id: an id is 1 to 36 visible ASCII characters, from ! to ~")
    }
    let held = names[name] ?? strdup(name)!
    names[name] = held
    return held
  }

  /// A far side of a medium I host over sent a frame while its ether was not attached: the ether is attached for
  /// the frame, and let go again when nothing of mine came to stand on it.
  private func arrived(_ ether: any PortalsEther, _ frame: [UInt8]) {
    guard let link = try? attach(ether) else { return }
    receive(frame, on: link)
    release()
  }

  /// A medium I host over ended by itself: each name exposed over it is taken back, and its visitors are gone with
  /// `reason`, told to its `onClose`.
  private func lost(_ medium: ObjectIdentifier, _ reason: PortalError) {
    for (name, exposure) in exposed where ObjectIdentifier(exposure.medium) == medium {
      for visitor in visitors.values where visitor.name == name {
        portal_leave(core, visitor.connection)
        end(visitor.connection, reason, tell: true)
      }
      unexpose(name)
    }
  }

  /// A whole frame arrived on a link. The C core's `who`, who the medium vouches for, is the medium's word for the
  /// far side as a number: a visitor's connection takes frames only from the far side it began with. An empty frame
  /// holds nothing to read, and every connection on the link says where it stands. The replies not said yet are tried
  /// again after the frame: what it confirmed may have made room for them.
  private func receive(_ frame: [UInt8], on link: UInt32) {
    if frame.isEmpty { portals_say(core, link) }
    sender = ethers[link]?.who ?? ""
    let who = UInt32(truncatingIfNeeded: sender.hashValue)
    frame.withUnsafeBufferPointer { frame in
      var arrival = portal_arrive(link, who, frame.baseAddress, frame.count)
      var event = portal_event()
      while portal_next(core, &arrival, &event) { handle(event, on: link) }
    }
    sayUnsaid()
    portal_flush(core)
  }

  /// The ether on a link is let go: nothing more leaves through it, every connection on it ends with `reason`,
  /// and the ether is detached.
  private func drop(_ link: UInt32, _ reason: PortalError) {
    guard let ether = ethers.removeValue(forKey: link) else { return }
    let connections =
      hosts.values.filter { $0.link == link }.map(\.connection) + visitors.values.filter { $0.link == link }.map(\.connection)
    for connection in connections {
      portal_leave(core, connection)
      end(connection, reason, tell: true)
    }
    ether.detach()
  }

  /// Detaches every ether nothing of mine stands on. The C core says what stands: it holds a far side's connection
  /// from the frame that lets it in, before there is a visitor to hold here.
  private func release() {
    for (link, ether) in ethers where !portals_stands(core, link) {
      ethers[link] = nil
      ether.detach()
    }
  }

  /// What a call of mine comes to, waited for until `timeout` where one is given. Its frame leaves once the answer
  /// has a place to land.
  private func answer(_ key: Key, within timeout: Duration?) async throws -> Any? {
    try await withCheckedThrowingContinuation { answer in
      let timer = timeout.map { wait in
        Task {
          try await Task.sleep(for: wait)
          settle(key, .failure(PortalError(code: "timeout")))
        }
      }
      waiting[key] = (answer, timer)
      portal_flush(core)
    }
  }

  private func settle(_ key: Key, _ result: Result<Any?, Error>) {
    guard let wait = waiting.removeValue(forKey: key) else { return }
    wait.timer?.cancel()
    wait.answer.resume(with: result)
  }

  /// A connection is over: what waits on it throws `reason`, its replies not said yet are dropped, and its ether is
  /// let go when it was the last on it. `tell`: it did not end by an act of mine on it.
  private func end(_ connection: UInt32, _ reason: PortalError, tell: Bool) {
    let host = hosts.removeValue(forKey: connection), visitor = visitors.removeValue(forKey: connection)
    guard host != nil || visitor != nil else { return }
    for key in waiting.keys where key.connection == connection { settle(key, .failure(reason)) }
    unsaid.removeAll { $0.ref.connection == connection }
    release()
    host?.ended(reason, tell: tell)
    visitor?.over = reason
    if tell, let visitor { exposed[visitor.name]?.onClose?(visitor, reason) }
  }

  /// One event of a frame that came on a link. What it points to in the frame is copied at once.
  private func handle(_ event: portal_event, on link: UInt32) {
    let key = Key(connection: event.ref.connection, index: event.ref.index)
    let body = copy(event.body)
    switch event.type {
    case PORTAL_OPEN where hosts[key.connection] == nil:  // a visitor has come in
      let name = String(decoding: copy(event.ref.name) ?? [], as: UTF8.self)
      let visitor = Visitor(name: name, who: ethers[link]?.who ?? "", connection: key.connection, link: link, core: self)
      visitors[key.connection] = visitor
      exposed[name]?.onOpen?(visitor)
    case PORTAL_OPEN:
      settle(key, .success(nil))
    case PORTAL_REPLY where event.code == PORTAL_OK:
      settle(key, Result { try body.map(unpack) })
    case PORTAL_REPLY:
      settle(key, .failure(PortalError(event.code, body)))
    case PORTAL_CLOSE:
      end(key.connection, PortalError(event.code, body), tell: true)
    case PORTAL_CALL:
      run(event.ref, String(decoding: copy(event.method) ?? [], as: UTF8.self), body)
    default:
      break
    }
  }

  /// Runs an action of mine that the other side called, and replies with what it comes to: one I brought when I
  /// entered, or one exposed under a name of mine that a visitor called.
  private func run(_ ref: portal_ref, _ method: String, _ payload: [UInt8]?) {
    var action = hosts[ref.connection]?.actions[method]
    if let visitor = visitors[ref.connection], let exposedAction = exposed[visitor.name]?.actions[method] {
      action = { try await exposedAction($0, visitor) }
    }
    guard let action else {
      reply(ref, .failure(PortalError(code: "unknown")))
      return
    }
    Task {
      do {
        reply(ref, .success(try await action(payload.map(unpack)).map(pack)))
      } catch {
        reply(ref, .failure(error as? PortalError ?? PortalError(code: "failed", message: "\(error)")))
      }
      portal_flush(core)
    }
  }

  /// Replies to a call of theirs with a value, packed, or with an error. It is said after the replies made before it.
  private func reply(_ ref: portal_ref, _ answer: Result<[UInt8]?, PortalError>) {
    unsaid.append((ref, answer))
    sayUnsaid()
  }

  /// Says the replies not said yet, in the order they were made, and what the core takes leaves at the next flush.
  /// The core does not take a reply its connection's queue has no room for while entries of mine there wait to be
  /// confirmed. A reply whose connection is over is dropped.
  private func sayUnsaid() {
    unsaid.removeAll { kept in
      guard hosts[kept.ref.connection] != nil || visitors[kept.ref.connection] != nil else { return true }
      return withUnsafePointer(to: kept.ref) { ref in
        switch kept.answer {
        case .success(let value):
          return withBytes(value) { portal_reply(core, ref, $0) }
        case .failure(let error):
          let code = portal_code(UInt32(codes.dropFirst().firstIndex(of: error.code) ?? Int(PORTAL_FAILED.rawValue)))
          return error.message.isEmpty ? portal_fail(core, ref, code, nil) : portal_fail(core, ref, code, error.message)
        }
      }
    }
  }
}

/// The host's side of a connection, as its visitor sees it: what `enter` gives.
@MainActor public final class HostSide {
  /// The name entered.
  public let name: String
  /// Why the connection is over. nil while it stands.
  public private(set) var over: PortalError?
  let connection, link: UInt32
  let actions: VisitorActions
  private let onClose: (@MainActor (PortalError) -> Void)?
  private let core: PortalsCore

  init(
    name: String, connection: UInt32, link: UInt32, actions: VisitorActions,
    onClose: (@MainActor (PortalError) -> Void)?, core: PortalsCore
  ) {
    self.name = name
    self.connection = connection
    self.link = link
    self.actions = actions
    self.onClose = onClose
    self.core = core
  }

  /// Calls an action of the host's, and waits for its answer for as long as the connection lives: the core says the
  /// call again until the host confirms it, and the host runs it once. `timeout`, where given, is a wait of the
  /// caller's own: when it runs out, `timeout` is thrown, and the call is not taken back: it may still arrive and
  /// run, and its answer is dropped. `payload` nil is no payload. Throws a `PortalError`: `gone` where the
  /// connection ends while the call waits, and at once where it is over.
  public func call(_ action: String, _ payload: Any? = nil, timeout: Duration? = nil) async throws -> Any? {
    if let over { throw over }
    return try await core.call(connection, action, payload, within: timeout)
  }

  /// Leaves.
  public func close() {
    core.leave(connection)
  }

  func ended(_ reason: PortalError, tell: Bool) {
    over = reason
    if tell { onClose?(reason) }
  }
}

/// The visitor's side of a connection, as its host sees it: one who entered a name of mine.
@MainActor public final class Visitor {
  /// The name of mine they entered.
  public let name: String
  /// What the medium says about who they are: on a socket, their address. Empty when it says nothing.
  public let who: String
  /// Why the visit is over. nil while it stands.
  public internal(set) var over: PortalError?
  let connection, link: UInt32
  private let core: PortalsCore

  init(name: String, who: String, connection: UInt32, link: UInt32, core: PortalsCore) {
    self.name = name
    self.who = who
    self.connection = connection
    self.link = link
    self.core = core
  }

  /// Calls an action they brought when they entered, and waits for its answer as `HostSide.call` does, for as long
  /// as the visit lives or for the `timeout` given. `payload` nil is no payload. Throws a `PortalError`, at once
  /// when the visit is over.
  public func call(_ action: String, _ payload: Any? = nil, timeout: Duration? = nil) async throws -> Any? {
    if let over { throw over }
    return try await core.call(connection, action, payload, within: timeout)
  }

  /// Ends the visit: they get the ended frame.
  public func close() {
    core.leave(connection)
  }
}
