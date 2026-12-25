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
  /// identifies nobody. The core reads it for each frame, and a connection accepts frames from one sender only: the
  /// same ether, with the same `who`. That is the sender that began the connection, or for a visit of this side, the
  /// sender that accepted it. So `who` must not change while a connection is open: the core would drop its frames.
  var who: String { get }
  /// Whether this side can send over the medium only in the response to a frame that arrives, as a server over HTTP.
  /// `send` then drops each frame for which no request is open, and the core responds to every frame of a connection on
  /// which this side has unacknowledged entries: the frame that carried them may have been dropped, or its response
  /// lost. The core reads this for each frame. False if the ether does not implement it.
  var onlyResponds: Bool { get }
  /// The core starts using the ether.
  ///
  /// An empty frame passed to `receive` makes the core resend the unacknowledged entries on the ether immediately,
  /// instead of at its next resend interval: a medium that may have lost frames passes one when it is back.
  ///
  /// - Parameters:
  ///   - receive: From this call on, called with every frame that arrives.
  ///   - ended: Called once if the medium ends on its own, with a human-readable reason.
  /// - Throws: An error if the medium is not available.
  func attach(
    receive: @escaping @MainActor @Sendable ([UInt8]) -> Void, ended: @escaping @MainActor @Sendable (String) -> Void
  ) throws
  /// Sends one frame. Called at the end of a run of the main actor, once for each connection that has something to
  /// send. An ended frame is sent immediately, after what its connection still has to send: only then is `send` called
  /// before `receive` returns. The core is working while it calls `send`, so `send` must not call back into the core
  /// before it returns.
  ///
  /// `send` may drop a frame that it cannot send, and may replace a frame that is not sent yet with the next one of the
  /// same connection: a later frame carries the entries that are not acknowledged. The ended frame is sent only once.
  func send(_ frame: [UInt8])
  /// The core stops using the ether. Frames already passed to `send` still go out, then the medium is released.
  func detach()
}

extension PortalsEther {
  public var who: String { "" }
  public var onlyResponds: Bool { false }
}

/// An ether that calls `ended` only if the other end of its medium rejects this side. Every connection on it then ends
/// with `denied`. When any other ether calls `ended`, its connections end with `gone`.
@MainActor protocol RejectableEther: PortalsEther {}

/// A medium that serves many peers, such as a listening socket, and that this side exposes names over. Each peer has
/// its own ether, which must be the same object for all frames of a connection. The core holds the ether for as long as
/// it holds a connection that began on it.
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
  private(set) var table: [String: Action]

  public init(dictionaryLiteral elements: (String, Action)...) {
    table = Dictionary(uniqueKeysWithValues: elements)
  }

  /// The action under a name. Setting it to nil removes the action.
  public subscript(name: String) -> Action? {
    get { table[name] }
    set { table[name] = newValue }
  }
}

/// The actions a visitor provides when it enters, each under its own name: the type `open` takes. Written and
/// filled in the same way as `Actions`.
public struct VisitorActions: ExpressibleByDictionaryLiteral {
  private(set) var table: [String: VisitorAction]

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

/// How many calls of the other side one connection can have without a reply. The other side decides how many calls it
/// makes, and each of them uses memory until the core has queued its reply.
private let maxUnreplied = 256

/// Returns a copy of the bytes of a piece of a frame, or nil if there are none.
private func copy(_ bytes: portal_bytes) -> [UInt8]? {
  bytes.at.map { Array(UnsafeBufferPointer(start: $0, count: bytes.length)) }
}

/// Calls `use` with the bytes in the form the core takes, valid only while `use` runs. nil is passed as no bytes.
private func withBytes<T>(_ bytes: [UInt8]?, _ use: (portal_bytes) -> T) -> T {
  guard let bytes else { return use(portal_bytes(at: nil, length: 0)) }
  return bytes.withUnsafeBufferPointer { use(portal_bytes(at: $0.baseAddress, length: $0.count)) }
}

/// Checks the names of the actions that this side is about to provide.
///
/// - Throws: `failed` if a name is empty or starts with `@`, because the paradigm forbids it, or if it contains a null
///   character, which the C core reads as the end of the name.
private func checkNames(_ actions: some Collection<String>) throws {
  guard let name = actions.first(where: { $0.isEmpty || $0.utf8.first == UInt8(ascii: "@") || $0.utf8.contains(0) })
  else { return }
  throw PortalError(
    code: "failed",
    message: "\(name.debugDescription) is not a valid action name: "
      + "it must not be empty, start with @ or contain a null character")
}

/// The C portals core, on the main actor. Swift holds a pointer to the core and never reads its fields:
/// the limits it was built with are not the ones Swift sees in portals.h.
///
/// An ether is attached at the first `open` over it, and detached once the core no longer uses it. Each name is
/// exposed over a medium: the ether of a peer that sends a frame over the medium is attached to read that frame,
/// and stays attached from the frame that accepts the peer until its visit ends. A peer that was accepted but is
/// not heard from again before it opens its connection has its ether detached once it is quiet.
@MainActor public final class PortalsCore {
  /// A pending call of this side: its connection and its index. An `open` waits under index 0.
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
    // What the C core points to while the name is exposed: its description, its type and the names of its actions, and
    // the list of its actions.
    let strings: [UnsafeMutablePointer<CChar>?]
    let list: UnsafeMutableBufferPointer<portal_action>

    func free() {
      strings.forEach { Darwin.free($0) }
      list.deallocate()
    }
  }

  /// The calls of the other side of a connection whose reply the core has not queued: their actions are running, or
  /// their replies wait for space in the core's queue.
  private struct Unreplied {
    /// The number of these calls, including those whose replies wait.
    var calls = 0
    /// The replies that wait, in the order they were made.
    var replies: [(ref: portal_ref, answer: Result<[UInt8]?, PortalError>)] = []
  }

  /// A sender of frames (rule 19): an ether, and the `who` that it reported. Two ethers are two senders, even if they
  /// report the same `who`.
  struct Sender {
    /// The ether, held even while it is detached. So a medium that holds its peers' ethers weakly still has the ether
    /// of a quiet peer when the peer sends its next frame, and no other ether can have the same address.
    let ether: any PortalsEther
    let who: String
  }

  private var core: UnsafeMutablePointer<portals_core>!
  private let resendInterval: Duration
  private let maxDepth: Int
  /// The attached ethers, keyed by the link number the C core uses for each.
  private var ethers: [UInt32: any PortalsEther] = [:] { didSet { repeatWhileInUse() } }
  /// The names this side exposes.
  private var exposed: [String: Exposure] = [:] { didSet { repeatWhileInUse() } }
  private var repeating: Task<Void, Never>?
  private var lastLink: UInt32 = 0
  /// The senders, keyed by number. The number is the `who` that the C core gets with each frame of the sender, and
  /// compares. The numbers count from 1, and none is used for a second sender.
  private(set) var senders: [UInt32: Sender] = [:]
  private var lastSender: UInt32 = 0
  /// How many frames are being read: more than 1 if a callback of the application makes another frame arrive.
  private var framesBeingRead = 0
  /// Whether the frames of this run are scheduled, and not sent yet (see `scheduleFlush`).
  private var isFlushScheduled = false
  private var hosts: [UInt32: HostSide] = [:]  // by connection
  private var visitors: [UInt32: Visitor] = [:]  // by connection
  private var waiting: [Key: (answer: CheckedContinuation<Any?, Error>, timer: Task<Void, Error>?)] = [:]
  private var unreplied: [UInt32: Unreplied] = [:]  // by connection
  private var names: [String: UnsafeMutablePointer<CChar>] = [:]  // the core does not copy a name it enters or exposes

  /// Creates a core that exposes nothing and holds no connection.
  ///
  /// - Parameters:
  ///   - resendInterval: The interval at which the core resends the entries that are not acknowledged. It must be above
  ///     zero, and longer than the round-trip time of every medium that the core uses: otherwise, the core resends
  ///     entries whose acknowledgement is still in transit. A visitor from which no frame arrives for 8 intervals is
  ///     quiet: a new visitor replaces it when no slot is free.
  ///   - maxDepth: How many levels deep arrays and dictionaries can be nested in each other, in a payload or a result.
  ///     It must be from 1 to 512. A value that is nested deeper is neither sent nor read: its call fails with
  ///     `failed`, and the connection stays open.
  public init(resendInterval: Duration = .seconds(1), maxDepth: Int = 64) {
    precondition(resendInterval > .zero, "the resend interval must be above zero")
    precondition(
      (1 ... portals_built.depth).contains(maxDepth), "the maximum depth must be from 1 to \(portals_built.depth)")
    self.resendInterval = resendInterval
    self.maxDepth = maxDepth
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
        let who = call!.pointee.who
        let name = String(decoding: copy(call!.pointee.ref.name) ?? [], as: UTF8.self)
        let action = String(decoding: copy(call!.pointee.method) ?? [], as: UTF8.self)
        return MainActor.assumeIsolated {
          guard let sender = core.senders[who] else { return false }
          return core.exposed[name]?.allow?.asks(sender.who, action) ?? false
        }
      })
    if core == nil { fatalError("out of memory: could not allocate the portals core") }
  }

  deinit {
    portals_free(core)
    for name in names.values { free(name) }
    for exposure in exposed.values { exposure.free() }
  }

  /// Enters what a host exposes under `name`, over `ether`. The host may call `@describe` on this side: the reply
  /// contains `description`, `type` if it is set, and `actions`, with an empty object for each action, and no `id`.
  ///
  /// - Parameters:
  ///   - type: The type of what this side provides, such as `space`. If it is set, `@describe` includes it in its reply
  ///     and lists no actions, because the type defines them.
  ///   - actions: Actions for the host to call back.
  ///   - timeout: How long to wait to be accepted. When it expires, this side leaves, so that the other side does not
  ///     keep the connection.
  ///   - onClose: Called when the connection ends for any reason other than `close()` on this side, but never before
  ///     `open` returns, and never if `open` throws.
  /// - Throws: `failed` if the name is not an id, if the name of an action is empty, starts with `@` or contains a null
  ///   character, or if every slot of the core is taken; the error that the ether's `attach` throws, unchanged; and a
  ///   `PortalError` if this side is not accepted, if the connection ends before `open` returns, or when `timeout`
  ///   expires. Its code is `failed` if a frame of another version arrives from the host.
  public func open(
    _ name: String, over ether: any PortalsEther, description: String = "", type: String? = nil,
    actions: VisitorActions = [:], timeout: Duration = .seconds(10), onClose: (@MainActor (PortalError) -> Void)? = nil
  ) async throws -> HostSide {
    try checkNames(actions.table.keys)
    var provided: [String: Any] = [
      "description": description, "actions": type == nil ? actions.table.mapValues { _ in [String: Any]() } : [:],
    ]
    provided["type"] = type
    let described = try pack(provided, maxDepth: 3)  // `maxDepth` of the core is for the application's values
    let held = try hold(name)
    let link = try attach(ether)
    let connection = portal_open(core, held, link)
    // An id fits in a frame, so the core rejects one only when every slot is taken.
    guard connection != 0 else {
      release()
      throw PortalError(
        code: "failed", message: "limit reached: a core can hold at most \(portals_built.connections) connections")
    }
    let host = HostSide(
      name: name, connection: connection, link: link, actions: actions, described: described, onClose: onClose,
      core: self)
    hosts[connection] = host
    do {
      _ = try await answer(Key(connection: connection, index: 0), within: timeout)
    } catch let error as PortalError where error.code == "timeout" {
      portal_close(core, connection)
      end(connection, error, tell: false)
      throw error
    }
    // The connection may have ended after the host accepted this side and before this function continued.
    if let endReason = host.endReason { throw endReason }
    host.isReturned = true
    return host
  }

  /// Exposes actions under a name, over a medium that serves many peers.
  ///
  /// A peer that enters the name is a visitor, and each of its calls runs the action that the call names, with the
  /// payload and the visitor. A program on any other ether that the core has attached may enter the name too. When
  /// the medium ends on its own, the name is unexposed. A visitor may call `@describe`: the reply contains the name as
  /// `id`, `description`, `type` if it is set, and `actions`, with an empty object for each action.
  ///
  /// - Parameters:
  ///   - type: The type of what is exposed, such as `space`. If it is set, `@describe` includes it in its reply and
  ///     lists no actions, because the type defines them.
  ///   - allow: Who may enter and call. Without it, nobody may: every caller gets `denied`.
  ///   - onOpen: Called when a visitor's connection opens.
  ///   - onClose: Called when a visitor's connection ends for any reason other than `close()` or `unexpose` on this
  ///     side.
  /// - Throws: `failed` if the name is already exposed or is not an id, if the name of an action is empty, starts with
  ///   `@` or contains a null character, or if every slot is taken; the error that the medium's `host` throws,
  ///   unchanged.
  public func expose(
    _ name: String, over medium: any PortalsMedium, description: String = "", type: String? = nil,
    allow: Allow? = nil, actions: Actions = [:], onOpen: (@MainActor (Visitor) -> Void)? = nil,
    onClose: (@MainActor (Visitor, PortalError) -> Void)? = nil
  ) throws {
    guard exposed[name] == nil else { throw PortalError(code: "failed", message: "\"\(name)\" is already exposed") }
    let listed = actions.table.keys.sorted()  // so that the reply to `@describe` has the same bytes in every run
    try checkNames(listed)
    let held = try hold(name)
    // The C core calls this function for each call of an action, while it reads the frame that carries the call.
    let start: portal_run = { call, _, context in
      let core = Unmanaged<PortalsCore>.fromOpaque(context!).takeUnretainedValue()
      let call = call!.pointee
      MainActor.assumeIsolated { core.run(call) }
      return PORTAL_LATER  // `run` replies once the action has ended
    }
    let strings = ([description, type] + listed).map { text in text.flatMap { strdup($0) } }
    let list = UnsafeMutableBufferPointer<portal_action>.allocate(capacity: listed.count)
    _ = list.initialize(from: strings.dropFirst(2).map { portal_action(name: $0, run: start) })
    let exposure = Exposure(
      medium: medium, allow: allow, actions: actions, onOpen: onOpen, onClose: onClose, strings: strings, list: list)
    let described = portal_actions(type: strings[1], actions: list.baseAddress, count: list.count, check: nil)
    // The name is an id, and each action has a name and a function, so the core rejects them only when every slot is
    // taken.
    guard portal_expose(core, held, strings[0], described, Unmanaged.passUnretained(self).toOpaque()) else {
      exposure.free()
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
        exposure.free()
        throw error
      }
    }
    exposed[name] = exposure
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
    exposure.free()
    if !exposed.values.contains(where: { $0.medium === exposure.medium }) { exposure.medium.unhost() }
  }

  /// Drops an ether immediately: every connection on it ends with `gone`, which is passed to its `onClose`, or thrown
  /// by an `open` that is still waiting, and the ether is detached. Does nothing for an ether that is not attached.
  public func detach(_ ether: any PortalsEther) {
    guard let link = ethers.first(where: { $0.value === ether })?.key else { return }
    portal_flush(core)  // what was queued before is still sent
    drop(link, PortalError(code: "gone"))
  }

  func call(_ connection: UInt32, _ action: String, _ payload: Any?, within timeout: Duration?) async throws -> Any? {
    guard !action.isEmpty, !action.utf8.contains(0) else {
      throw PortalError(code: "failed", message: "the name of an action must not be empty or contain a null character")
    }
    let body = try payload.map { try pack($0, maxDepth: maxDepth) }
    let index = withBytes(body) { body in action.withCString { portal_call(core, connection, $0, body) } }
    guard index != 0 else { throw PortalError(code: "failed", message: "the call could not be queued") }
    return try await answer(Key(connection: connection, index: index), within: timeout)
  }

  func close(_ connection: UInt32) {
    guard hosts[connection] != nil || visitors[connection] != nil else { return }
    portal_close(core, connection)
    end(connection, PortalError(code: "gone", message: "left"), tell: false)
  }

  /// While an ether is attached or a name is exposed, the core resends whatever was not acknowledged once per
  /// `resendInterval`: an ether may lose a frame, and the first frame of an `open` may be sent before the medium is up.
  /// The replies not queued yet are retried at the same time. The same tick is the timer by which the core counts how
  /// long each visitor has been quiet, and at each tick the ether of a peer that went quiet before opening its
  /// connection is detached.
  private func repeatWhileInUse() {
    if ethers.isEmpty && exposed.isEmpty {
      repeating?.cancel()
      repeating = nil
    } else if repeating == nil {
      repeating = Task { [weak self, resendInterval] in
        while true {
          try? await Task.sleep(for: resendInterval)
          guard let self, !Task.isCancelled else { return }
          portal_tick(core)
          queueReplies()
          scheduleFlush()
        }
      }
    }
  }

  /// Returns the link of an ether, attaching the ether first if it is not attached. If its `attach` throws, the core
  /// does not keep the ether.
  private func attach(_ ether: any PortalsEther) throws -> UInt32 {
    if let link = ethers.first(where: { $0.value === ether })?.key { return link }
    lastLink += 1
    let link = lastLink, code = ether is any RejectableEther ? "denied" : "gone"
    try ether.attach(
      receive: { [weak self] frame in self?.receive(frame, on: link) },
      ended: { [weak self] reason in self?.drop(link, PortalError(code: code, message: reason)) })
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
        portal_close(core, visitor.connection)
        end(visitor.connection, reason, tell: true)
      }
      unexpose(name)
    }
  }

  /// Handles a whole frame that arrived on a link. A frame that arrives after its ether was detached is dropped,
  /// because its sender is not known. The C core gets the number of the sender: a connection accepts frames from one
  /// sender only (rule 19). An empty frame has nothing to read, and makes the core resend what is not acknowledged.
  /// The replies not queued yet are retried after the frame, since what it acknowledged may have freed space for them.
  private func receive(_ frame: [UInt8], on link: UInt32) {
    guard let ether = ethers[link] else { return }
    if frame.isEmpty { portals_resend(core, link) }
    let who = senderNumber(of: ether), callers = waiting.count
    framesBeingRead += 1
    frame.withUnsafeBufferPointer { frame in
      var arrival = portal_arrive(link, who, frame.baseAddress, frame.count)
      arrival.piece.only_responds = ether.onlyResponds
      var event = portal_event()
      while portal_next(core, &arrival, &event) { handle(event, on: link) }
    }
    framesBeingRead -= 1
    // Each attached ether keeps the number of one sender. If there are more senders, one of them may be left over.
    if senders.count > ethers.count { forgetSenders() }
    queueReplies()
    // What can be left to send is the acknowledgement. A caller that the frame has resumed continues in a later run,
    // and `answer` schedules it then: the acknowledgement of the reply and the caller's next call are in one frame.
    if waiting.count == callers { scheduleFlush() }
  }

  /// Returns the number of the sender whose frame an attached ether passes on. A sender without a number gets the next
  /// one.
  private func senderNumber(of ether: any PortalsEther) -> UInt32 {
    let who = ether.who
    if let known = senders.first(where: { $0.value.ether === ether && $0.value.who == who })?.key { return known }
    lastSender += 1
    senders[lastSender] = Sender(ether: ether, who: who)
    return lastSender
  }

  /// Removes the senders that no longer need their number. The sender that a connection accepts frames from needs it
  /// for as long as the C core holds the connection: a peer may continue its connection after its ether was detached,
  /// and a host its visit after its ether has reported another `who`. An attached ether keeps the number of the `who`
  /// that it reports, so that its frames do not use up the numbers.
  ///
  /// Nothing is removed while a frame is being read. Its sender may be about to begin a connection, and `allow`, which
  /// is called first, may end another connection and with it the last use of the ether.
  private func forgetSenders() {
    guard framesBeingRead == 0 else { return }
    // The loop holds each sender until it ends. So an ether is not released, and cannot use the core in its `deinit`,
    // while `senders` is being changed.
    for (number, sender) in senders where !portals_holds(core, number) {
      let isReported = ethers.values.contains { $0 === sender.ether && $0.who == sender.who }
      if !isReported { senders[number] = nil }
    }
  }

  /// Drops the ether on a link: nothing more is sent through it, every connection on it ends with `reason`, and the
  /// ether is detached.
  private func drop(_ link: UInt32, _ reason: PortalError) {
    guard let ether = ethers.removeValue(forKey: link) else { return }
    let connections =
      hosts.values.filter { $0.link == link }.map(\.connection) + visitors.values.filter { $0.link == link }.map(\.connection)
    for connection in connections {
      portal_close(core, connection)
      end(connection, reason, tell: true)
    }
    ether.detach()
  }

  /// Detaches every ether that the core no longer uses, and removes the senders that no longer need their number. The C
  /// core reports what is in use: it holds a peer's connection from the frame that accepts the peer, before there is a
  /// visitor to hold here.
  private func release() {
    for (link, ether) in ethers where !portals_stands(core, link) {
      ethers[link] = nil
      ether.detach()
    }
    forgetSenders()
  }

  /// Sends what is queued, in one frame for each connection, at the end of this run of the main actor: after the code
  /// that is running has returned, and after the jobs that already wait for the main actor. What those jobs queue is
  /// sent in the same frame. Then the ethers that the core no longer uses are detached. Everything that queues a call
  /// or a reply calls this function.
  private func scheduleFlush() {
    guard !isFlushScheduled else { return }
    isFlushScheduled = true
    DispatchQueue.main.async { [self] in
      MainActor.assumeIsolated {
        isFlushScheduled = false
        portal_flush(core)
        release()
      }
    }
  }

  /// Returns the result of a call of this side, waiting until `timeout` if one is given. The call's frame is sent after
  /// this run, so `waiting` holds the continuation before the reply can arrive.
  private func answer(_ key: Key, within timeout: Duration?) async throws -> Any? {
    defer { scheduleFlush() }
    return try await withCheckedThrowingContinuation { answer in
      let timer = timeout.map { wait in
        Task {
          try await Task.sleep(for: wait)
          settle(key, .failure(PortalError(code: "timeout")))
        }
      }
      waiting[key] = (answer, timer)
      scheduleFlush()
    }
  }

  private func settle(_ key: Key, _ result: Result<Any?, Error>) {
    guard let wait = waiting.removeValue(forKey: key) else { return }
    wait.timer?.cancel()
    wait.answer.resume(with: result)
  }

  /// Ends a connection: the calls waiting on it throw `gone` with the message of `reason`, an `open` waiting on it
  /// throws `reason`, its replies not queued yet are dropped, and its ether is detached if it was the last connection
  /// on it.
  ///
  /// - Parameter tell: True if the connection did not end because this side acted on it. `reason` is then passed to
  ///   `onClose`, unless `open` has not returned the connection yet, because that `open` throws.
  private func end(_ connection: UInt32, _ reason: PortalError, tell: Bool) {
    let host = hosts.removeValue(forKey: connection), visitor = visitors.removeValue(forKey: connection)
    guard host != nil || visitor != nil else { return }
    let gone = PortalError(code: "gone", message: reason.message)
    for key in waiting.keys where key.connection == connection {
      settle(key, .failure(key.index == 0 ? reason : gone))
    }
    unreplied[connection] = nil
    release()
    host?.ended(reason, tell: tell)
    visitor?.endReason = reason
    if tell, let visitor { exposed[visitor.name]?.onClose?(visitor, reason) }
  }

  /// Handles one event of a frame that arrived on a link. The bytes it points to in the frame are copied immediately.
  private func handle(_ event: portal_event, on link: UInt32) {
    let key = Key(connection: event.ref.connection, index: event.ref.index)
    switch event.type {
    case PORTAL_OPEN where hosts[key.connection] == nil:  // a visitor's connection opened
      let name = String(decoding: copy(event.ref.name) ?? [], as: UTF8.self)
      let visitor = Visitor(name: name, who: ethers[link]?.who ?? "", connection: key.connection, link: link, core: self)
      visitors[key.connection] = visitor
      exposed[name]?.onOpen?(visitor)
    case PORTAL_OPEN:
      settle(key, .success(nil))
    case PORTAL_REPLY where event.code == PORTAL_OK:
      settle(key, Result { try copy(event.body).map { try unpack($0, maxDepth: maxDepth) } })
    case PORTAL_REPLY:
      settle(key, .failure(PortalError(event.code, copy(event.body))))
    case PORTAL_CLOSE:
      end(key.connection, PortalError(event.code, copy(event.body)), tell: true)
    case PORTAL_CALL:
      run(event)
    default:
      break
    }
  }

  /// Runs an action of this side that the other side called, and replies with its result. The action is either one
  /// that this side provided when it entered, or one exposed under a name of this side that a visitor called. The C
  /// core replies to `@describe` for a name this side exposes, so a call to `@describe` that arrives here is into a
  /// visit: it is replied to with what this side provided, and its payload is not read. The C core also replies to a
  /// visitor's call that names no action, unless the name was exposed with no actions.
  ///
  /// A call that arrives while `maxUnreplied` calls of its connection have no reply gets `failed`, before the replies
  /// that wait. If the core has no space for that reply, the connection ends with `gone`. Both carry the same message.
  private func run(_ call: portal_event) {
    let ref = call.ref, method = String(decoding: copy(call.method) ?? [], as: UTF8.self), payload = copy(call.body)
    let connection = ref.connection, host = hosts[connection], visitor = visitors[connection]
    guard host != nil || visitor != nil else { return }  // a connection this side does not hold
    guard unreplied[connection, default: Unreplied()].calls < maxUnreplied else {
      let message = "limit reached: a connection can have at most \(maxUnreplied) calls without a reply"
      if queue((ref, .failure(PortalError(code: "failed", message: message)))) { return }
      portals_close(core, connection, message)
      return end(connection, PortalError(code: "gone", message: message), tell: true)
    }
    unreplied[connection, default: Unreplied()].calls += 1
    if method == "@describe", let host { return reply(ref, .success(host.described)) }
    var action = host?.actions[method]
    if let visitor, let exposedAction = exposed[visitor.name]?.actions[method] {
      action = { try await exposedAction($0, visitor) }
    }
    guard let action else { return reply(ref, .failure(PortalError(code: "unknown"))) }
    Task {
      do {
        let result = try await action(payload.map { try unpack($0, maxDepth: maxDepth) })
        reply(ref, .success(try result.map { try pack($0, maxDepth: maxDepth) }))
      } catch {
        reply(ref, .failure(error as? PortalError ?? PortalError(code: "failed", message: "\(error)")))
      }
    }
  }

  /// Replies to a call of the other side with a packed value or with an error. The reply is queued after the replies
  /// made before it on the same connection. A reply whose connection has ended is dropped.
  private func reply(_ ref: portal_ref, _ answer: Result<[UInt8]?, PortalError>) {
    guard unreplied[ref.connection] != nil else { return }
    unreplied[ref.connection]!.replies.append((ref, answer))
    if unreplied[ref.connection]!.replies.count == 1 { queueReplies(on: ref.connection) }
  }

  /// Passes the replies that wait to the core, on every connection.
  private func queueReplies() {
    for connection in unreplied.keys { queueReplies(on: connection) }
  }

  /// Passes the replies that wait on a connection to the core, in the order they were made, up to the first one that
  /// the core does not accept. Those it accepts are sent at the next flush.
  private func queueReplies(on connection: UInt32) {
    guard let queued = unreplied[connection]?.replies.prefix(while: queue).count, queued > 0 else { return }
    unreplied[connection]!.replies.removeFirst(queued)
    unreplied[connection]!.calls -= queued
  }

  /// Passes a reply to the core.
  ///
  /// - Returns: False if the core does not accept it: its connection's queue has no space for it while entries of this
  ///   side there wait to be acknowledged.
  private func queue(_ reply: (ref: portal_ref, answer: Result<[UInt8]?, PortalError>)) -> Bool {
    let isQueued = withUnsafePointer(to: reply.ref) { ref in
      switch reply.answer {
      case .success(let value):
        return withBytes(value) { portal_reply(core, ref, $0) }
      case .failure(let error):
        let code = portal_code(UInt32(codes.dropFirst().firstIndex(of: error.code) ?? Int(PORTAL_FAILED.rawValue)))
        return error.message.isEmpty ? portal_fail(core, ref, code, nil) : portal_fail(core, ref, code, error.message)
      }
    }
    if isQueued { scheduleFlush() }
    return isQueued
  }
}

/// The host's side of a connection, as its visitor sees it. `open` returns it.
@MainActor public final class HostSide {
  /// The name entered.
  public let name: String
  /// Why the connection ended, or nil while it is open.
  public private(set) var endReason: PortalError?
  /// Whether `open` has returned this object. If the connection ends before that, `open` throws, and `onClose` is not
  /// called.
  var isReturned = false
  let connection, link: UInt32
  let actions: VisitorActions
  /// This side's reply to `@describe`, packed.
  let described: [UInt8]
  private let onClose: (@MainActor (PortalError) -> Void)?
  private let core: PortalsCore

  init(
    name: String, connection: UInt32, link: UInt32, actions: VisitorActions, described: [UInt8],
    onClose: (@MainActor (PortalError) -> Void)?, core: PortalsCore
  ) {
    self.name = name
    self.connection = connection
    self.link = link
    self.actions = actions
    self.described = described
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
  /// - Throws: A `PortalError`: `gone` if the connection ends while the call waits, the error in `endReason`
  ///   immediately if the connection has already ended, and `failed` if `action` is empty or contains a null character.
  public func call(_ action: String, _ payload: Any? = nil, timeout: Duration? = nil) async throws -> Any? {
    if let endReason { throw endReason }
    return try await core.call(connection, action, payload, within: timeout)
  }

  /// Leaves the connection.
  public func close() {
    core.close(connection)
  }

  func ended(_ reason: PortalError, tell: Bool) {
    endReason = reason
    if tell && isReturned { onClose?(reason) }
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
  public internal(set) var endReason: PortalError?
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
  /// as long as the visit is open. Called with `@describe`, it returns the visitor's description of what it provides.
  ///
  /// - Parameters:
  ///   - payload: The payload, or nil for no payload.
  ///   - timeout: How long the caller waits, if given.
  /// - Throws: A `PortalError`, immediately if the visit has already ended.
  public func call(_ action: String, _ payload: Any? = nil, timeout: Duration? = nil) async throws -> Any? {
    if let endReason { throw endReason }
    return try await core.call(connection, action, payload, within: timeout)
  }

  /// Ends the visit. The visitor receives the ended frame.
  public func close() {
    core.close(connection)
  }
}
