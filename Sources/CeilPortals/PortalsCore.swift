// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CPortals
import Foundation

public struct PortalError: Error, Sendable, CustomStringConvertible {
  public let code: String     // denied, unknown, failed, gone, timeout
  public let message: String  // "" if there is no message

  public init(code: String, message: String = "") {
    self.code = code
    self.message = message
  }

  /// The code and the message, such as "gone: left", or the code alone if there is no message.
  public var description: String { message.isEmpty ? code : "\(code): \(message)" }

  /// Creates an error from a code of the core, given by its number, and the message bytes that came with it.
  init(_ code: portal_code, _ message: [UInt8]?) {
    self.init(code: codes[Int(code.rawValue)], message: String(decoding: message ?? [], as: UTF8.self))
  }
}

/// A rule for who may enter a name that this side exposes and call its actions. It is called for every call into
/// the name, starting with the call that enters (`@enter`), with the sender's identity as reported by the ether
/// (empty if the ether identifies nobody) and the name of the action called. A call for which it returns false
/// fails with `denied`. A name exposed without a rule accepts nobody.
public struct Allow {
  let asks: @MainActor (_ who: String, _ action: String) -> Bool

  public init(_ asks: @escaping @MainActor (_ who: String, _ action: String) -> Bool) {
    self.asks = asks
  }

  /// Accepts everyone, for an application that intends to.
  public static var everyone: Allow { Allow { _, _ in true } }
}

/// An ether: the code that knows a medium and carries frames over it.
@MainActor public protocol PortalsEther: AnyObject {
  /// The sender's identity, as reported by the ether, such as the address of a connection. Empty if the ether
  /// identifies nobody.
  var who: String { get }
  /// The core starts using the ether.
  ///
  /// An empty frame passed to `receive` makes every connection on the ether send its state, even a connection with
  /// no unacknowledged entries: a medium that may have lost frames passes one when it is back.
  ///
  /// - Parameters:
  ///   - receive: From this call on, called with every frame that arrives.
  ///   - ended: Called once if the medium ends on its own, with a human-readable reason.
  /// - Throws: An error if the medium is not available.
  func attach(
    receive: @escaping @MainActor @Sendable ([UInt8]) -> Void, ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws
  /// Sends one frame. Called while the core is working: it must not call back into the core before it returns.
  func send(_ frame: [UInt8])
  /// The core stops using the ether. Frames already passed to `send` still go out, then the medium is released.
  func detach()
}

extension PortalsEther {
  public var who: String { "" }
}

/// A medium that serves many peers, such as a listening socket, and that this side exposes names over. Each peer
/// has its own ether.
@MainActor public protocol PortalsMedium: AnyObject {
  /// The core starts hosting over the medium.
  ///
  /// - Parameters:
  ///   - arrived: From this call on, called whenever a peer sends a frame while its ether is not attached, with the
  ///     peer's ether and the frame.
  ///   - ended: Called once if the medium ends on its own, with a human-readable reason.
  /// - Throws: An error if the medium is not available.
  func host(
    arrived: @escaping @MainActor @Sendable (any PortalsEther, [UInt8]) -> Void,
    ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws
  /// The core stops hosting over the medium.
  func unhost()
}

/// An action that a visitor provides when it enters, for the host to call back. The payload and the result are JSON
/// values as Foundation represents them.
public typealias VisitorAction = @MainActor (Any?) async throws -> Any?

/// An action exposed under a name. It is called with the payload and the visitor that made the call. The payload
/// and the result are JSON values as Foundation represents them.
public typealias Action = @MainActor (Any?, Visitor) async throws -> Any?

// A table of actions is a separate type, not a dictionary: a dictionary of functions passed as a dictionary of
// another function type compiles, is cast at run time, and the cast crashes the application.

/// The actions exposed under a name, each under its own name: the type `expose` takes. Written inline, it is a
/// dictionary literal, `["hello": { _, visitor in "hello" }]`. Kept in a variable, it is `var actions: Actions = [:]`
/// and is filled by name: `actions["hello"] = { _, visitor in "hello" }`.
public struct Actions: ExpressibleByDictionaryLiteral {
  private var table: [String: Action]

  public init(dictionaryLiteral elements: (String, Action)...) {
    table = Dictionary(uniqueKeysWithValues: elements)
  }

  /// The action under a name. Setting it to nil removes the action.
  public subscript(name: String) -> Action? {
    get { table[name] }
    set { table[name] = newValue }
  }
}

/// The actions a visitor provides when it enters, each under its own name: the type `enter` takes. Written and
/// filled in the same way as `Actions`.
public struct VisitorActions: ExpressibleByDictionaryLiteral {
  private var table: [String: VisitorAction]

  public init(dictionaryLiteral elements: (String, VisitorAction)...) {
    table = Dictionary(uniqueKeysWithValues: elements)
  }

  /// The action under a name. Setting it to nil removes the action.
  public subscript(name: String) -> VisitorAction? {
    get { table[name] }
    set { table[name] = newValue }
  }
}

/// The codes of portals.h, indexed by their number.
private let codes = ["ok", "denied", "unknown", "failed", "gone", "timeout"]

/// Returns a copy of the bytes of a piece of a frame, or nil if there are none.
private func copy(_ bytes: portal_bytes) -> [UInt8]? {
  bytes.at.map { Array(UnsafeBufferPointer(start: $0, count: bytes.length)) }
}

/// Calls `use` with the bytes in the form the core takes, valid only while `use` runs. nil is passed as no bytes.
private func withBytes<T>(_ bytes: [UInt8]?, _ use: (portal_bytes) -> T) -> T {
  guard let bytes else { return use(portal_bytes(at: nil, length: 0)) }
  return bytes.withUnsafeBufferPointer { use(portal_bytes(at: $0.baseAddress, length: $0.count)) }
}

/// The C portals core, on the main actor. Swift holds a pointer to the core and never reads its fields:
/// the limits it was built with are not the ones Swift sees in portals.h.
///
/// An ether is attached at the first `enter` over it, and detached once the core no longer uses it. Each name is
/// exposed over a medium: the ether of a peer that sends a frame over the medium is attached to read that frame,
/// and stays attached from the frame that accepts the peer until its visit ends. A peer that was accepted but is
/// not heard from again before it opens its connection has its ether detached once it is quiet.
@MainActor public final class PortalsCore {
  /// A pending call of this side: its connection and its index. An `enter` waits under index 0.
  private struct Key: Hashable {
    let connection, index: UInt32
  }

  /// A name this side exposes, and what it was exposed with.
  private struct Exposure {
    let medium: any PortalsMedium
    let allow: Allow?
    let actions: Actions
    let onOpen: (@MainActor (Visitor) -> Void)?
    let onClose: (@MainActor (Visitor, PortalError) -> Void)?
    let strings: [UnsafeMutablePointer<CChar>?]  // its description and its type, kept by the C core while it is exposed
  }

  private var core: UnsafeMutablePointer<portals_core>!
  /// The attached ethers, keyed by the link number the C core uses for each.
  private var ethers: [UInt32: any PortalsEther] = [:] { didSet { repeatWhileInUse() } }
  /// The names this side exposes.
  private var exposed: [String: Exposure] = [:] { didSet { repeatWhileInUse() } }
  private var repeating: Task<Void, Never>?
  private var lastLink: UInt32 = 0
  /// The sender's identity, as reported by the ether, for the frame being read: the `who` passed to `allow`.
  private var sender = ""
  private var hosts: [UInt32: HostSide] = [:]  // by connection
  private var visitors: [UInt32: Visitor] = [:]  // by connection
  private var waiting: [Key: (answer: CheckedContinuation<Any?, Error>, timer: Task<Void, Error>?)] = [:]
  /// Replies to incoming calls that the core has not queued yet, in the order they were made.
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
        // A call into a name this side exposes: the name's `allow` decides; without one, nobody is accepted.
        let core = Unmanaged<PortalsCore>.fromOpaque(context!).takeUnretainedValue()
        let name = String(decoding: copy(call!.pointee.ref.name) ?? [], as: UTF8.self)
        let action = String(decoding: copy(call!.pointee.method) ?? [], as: UTF8.self)
        return MainActor.assumeIsolated { core.exposed[name]?.allow?.asks(core.sender, action) ?? false }
      })
    if core == nil { fatalError("out of memory: could not allocate the portals core") }
  }

  deinit {
    portals_free(core)
    for name in names.values { free(name) }
    for exposure in exposed.values { exposure.strings.forEach { free($0) } }
  }

  /// Enters what a host exposes under `name`, over `ether`.
  ///
  /// - Parameters:
  ///   - actions: Actions for the host to call back.
  ///   - timeout: How long to wait to be accepted. When it expires, this side leaves, so that the other side does not
  ///     keep the connection.
  /// - Throws: `failed` if the name is not an id or every slot of the core is taken; the error that the ether's
  ///   `attach` throws, unchanged; and a `PortalError` if this side is not accepted, or when `timeout` expires.
  public func enter(
    _ name: String, over ether: any PortalsEther, actions: VisitorActions = [:],
    timeout: Duration = .seconds(10), onClose: (@MainActor (PortalError) -> Void)? = nil
  ) async throws -> HostSide {
    let held = try hold(name)
    let link = try attach(ether)
    let connection = portal_enter(core, held, link)
    // An id fits in a frame, so the core rejects one only when every slot is taken.
    guard connection != 0 else {
      release()
      throw PortalError(
        code: "failed", message: "limit reached: a core can hold at most \(portals_built.connections) connections")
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

  /// Exposes actions under a name, over a medium that serves many peers.
  ///
  /// A peer that enters the name is a visitor, and each of its calls runs the action that the call names, with the
  /// payload and the visitor. A program on any other ether that the core has attached may enter the name too. When
  /// the medium ends on its own, the name is unexposed.
  ///
  /// - Parameters:
  ///   - type: The type of what is exposed, such as `env`. If it is set, `@describe` includes it in its reply.
  ///   - allow: Who may enter and call. Without it, nobody may: every caller gets `denied`.
  ///   - onOpen: Called when a visitor's connection opens.
  ///   - onClose: Called when a visitor's connection ends for any reason other than `close()` or `unexpose` on this
  ///     side.
  /// - Throws: `failed` if the name is already exposed or is not an id, or if every slot is taken; the error that
  ///   the medium's `host` throws, unchanged.
  public func expose(
    _ name: String, over medium: any PortalsMedium, description: String = "", type: String? = nil,
    allow: Allow? = nil, actions: Actions = [:], onOpen: (@MainActor (Visitor) -> Void)? = nil,
    onClose: (@MainActor (Visitor, PortalError) -> Void)? = nil
  ) throws {
    guard exposed[name] == nil else { throw PortalError(code: "failed", message: "\"\(name)\" is already exposed") }
    let held = try hold(name)
    let strings: [UnsafeMutablePointer<CChar>?] = [strdup(description), type.flatMap { strdup($0) }]
    // No actions on the C side: every call into the name reaches Swift as PORTAL_CALL. So the core rejects an id
    // only when every slot is taken.
    let none = portal_actions(type: strings[1].map { UnsafePointer($0) }, actions: nil, count: 0, check: nil)
    guard portal_expose(core, held, strings[0], none, nil) else {
      strings.forEach { free($0) }
      throw PortalError(
        code: "failed", message: "limit reached: a core can expose at most \(portals_built.exposed) names")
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

  /// Unexposes a name. Its visitors receive the ended frame, and their connections end with `gone`, without a call
  /// to `onClose`. A peer that was accepted but has not opened its connection yet also receives the ended frame.
  /// Does nothing for a name that is not exposed.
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

  /// Drops an ether immediately: every connection on it ends with `gone`, which is passed to its `onClose` and thrown
  /// by an `enter` that is still waiting, and the ether is detached. Does nothing for an ether that is not attached.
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

  /// While an ether is attached or a name is exposed, the core resends once a second whatever was not acknowledged:
  /// an ether may lose a frame, and the first frame of an `enter` may be sent before the medium is up. The replies not
  /// queued yet are retried at the same time. The same one-second tick is the timer by which the core counts how long
  /// each visitor has been quiet, and at each tick the ether of a peer that went quiet before opening its connection
  /// is detached.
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

  /// Returns the link of an ether, attaching the ether first if it is not attached. If its `attach` throws, the core
  /// does not keep the ether.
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

  /// Returns the name as the core holds it, kept for as long as the core exists.
  ///
  /// - Throws: `failed` if the name is not an id, because the core accepts no other names.
  private func hold(_ name: String) throws -> UnsafeMutablePointer<CChar> {
    guard withBytes(Array(name.utf8), portal_is_id) else {
      throw PortalError(
        code: "failed", message: "\"\(name)\" is not a valid id: an id must be 1 to 36 visible ASCII characters (! to ~)")
    }
    let held = names[name] ?? strdup(name)!
    names[name] = held
    return held
  }

  /// Called when a peer on a medium this side hosts over sends a frame while its ether is not attached. The ether
  /// is attached to read the frame, and detached again if the core does not need it after that frame.
  private func arrived(_ ether: any PortalsEther, _ frame: [UInt8]) {
    guard let link = try? attach(ether) else { return }
    receive(frame, on: link)
    release()
  }

  /// Called when a medium this side hosts over ends on its own. Each name exposed over it is unexposed, and the
  /// connections of its visitors end with `reason`, which is passed to the name's `onClose`.
  private func lost(_ medium: ObjectIdentifier, _ reason: PortalError) {
    for (name, exposure) in exposed where ObjectIdentifier(exposure.medium) == medium {
      for visitor in visitors.values where visitor.name == name {
        portal_leave(core, visitor.connection)
        end(visitor.connection, reason, tell: true)
      }
      unexpose(name)
    }
  }

  /// Handles a whole frame that arrived on a link. The C core's `who`, the sender's identity as reported by the ether,
  /// is the ether's `who` as a number: a visitor's connection accepts frames only from the sender it began with. An
  /// empty frame has nothing to read, and makes every connection on the link send its state. The replies not queued
  /// yet are retried after the frame, since what it acknowledged may have freed space for them.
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

  /// Drops the ether on a link: nothing more is sent through it, every connection on it ends with `reason`, and the
  /// ether is detached.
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

  /// Detaches every ether that the core no longer uses. The C core reports what is in use: it holds a peer's
  /// connection from the frame that accepts the peer, before there is a visitor to hold here.
  private func release() {
    for (link, ether) in ethers where !portals_stands(core, link) {
      ethers[link] = nil
      ether.detach()
    }
  }

  /// Returns the result of a call of this side, waiting until `timeout` if one is given. The call's frame is sent
  /// only once the result has somewhere to land.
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

  /// Ends a connection: the calls waiting on it throw `reason`, its replies not queued yet are dropped, and its ether
  /// is detached if it was the last connection on it.
  ///
  /// - Parameter tell: True if the connection did not end because this side acted on it.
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

  /// Handles one event of a frame that arrived on a link. The bytes it points to in the frame are copied immediately.
  private func handle(_ event: portal_event, on link: UInt32) {
    let key = Key(connection: event.ref.connection, index: event.ref.index)
    let body = copy(event.body)
    switch event.type {
    case PORTAL_OPEN where hosts[key.connection] == nil:  // a visitor's connection opened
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

  /// Runs an action of this side that the other side called, and replies with its result. The action is either one
  /// that this side provided when it entered, or one exposed under a name of this side that a visitor called.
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

  /// Replies to a call of the other side with a packed value or with an error. The reply is queued after the replies
  /// made before it.
  private func reply(_ ref: portal_ref, _ answer: Result<[UInt8]?, PortalError>) {
    unsaid.append((ref, answer))
    sayUnsaid()
  }

  /// Passes the replies not queued yet to the core, in the order they were made; those the core accepts are sent at
  /// the next flush. The core does not accept a reply that its connection's queue has no space for while entries of
  /// this side there wait to be acknowledged. A reply whose connection has ended is dropped.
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

/// The host's side of a connection, as its visitor sees it. `enter` returns it.
@MainActor public final class HostSide {
  /// The name entered.
  public let name: String
  /// Why the connection ended, or nil while it is open.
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

  /// Calls an action of the host and waits for its result for as long as the connection is open. The core resends the
  /// call until the host acknowledges it, and the host runs it once.
  ///
  /// - Parameters:
  ///   - payload: The payload, or nil for no payload.
  ///   - timeout: How long the caller waits, if given. When it expires, `timeout` is thrown, but the call is not
  ///     cancelled: it may still arrive and run, and its reply is dropped.
  /// - Throws: A `PortalError`: `gone` if the connection ends while the call waits, and immediately if the connection
  ///   has already ended.
  public func call(_ action: String, _ payload: Any? = nil, timeout: Duration? = nil) async throws -> Any? {
    if let over { throw over }
    return try await core.call(connection, action, payload, within: timeout)
  }

  /// Leaves the connection.
  public func close() {
    core.leave(connection)
  }

  func ended(_ reason: PortalError, tell: Bool) {
    over = reason
    if tell { onClose?(reason) }
  }
}

/// The visitor's side of a connection, as its host sees it: a visitor that entered a name this side exposes.
@MainActor public final class Visitor {
  /// The name the visitor entered.
  public let name: String
  /// The visitor's identity, as reported by the ether, such as its address on a socket. Empty if the ether identifies
  /// nobody.
  public let who: String
  /// Why the visit ended, or nil while it is open.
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

  /// Calls an action that the visitor provided when it entered, and waits for its result as `HostSide.call` does, for
  /// as long as the visit is open.
  ///
  /// - Parameters:
  ///   - payload: The payload, or nil for no payload.
  ///   - timeout: How long the caller waits, if given.
  /// - Throws: A `PortalError`, immediately if the visit has already ended.
  public func call(_ action: String, _ payload: Any? = nil, timeout: Duration? = nil) async throws -> Any? {
    if let over { throw over }
    return try await core.call(connection, action, payload, within: timeout)
  }

  /// Ends the visit. The visitor receives the ended frame.
  public func close() {
    core.leave(connection)
  }
}
