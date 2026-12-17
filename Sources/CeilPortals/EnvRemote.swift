// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

/// The other side of an env, as a visitor reaches it: the actions `schema`, `get`, `set`, `call` and `observe` of the
/// env type, each at a path. A path is a list of names from the env down, and `[]` is the env itself. Errors of the env
/// are thrown unchanged.
///
/// `observe` depends on the env's change notifications: the env calls the visitor's action `changed` with the path of
/// each change. `PortalsCore.openEnv` enters an env with that action and returns a remote that receives them.
@MainActor public final class EnvRemote {
  private let env: @MainActor (_ action: String, _ payload: Any?) async throws -> Any?
  /// Whether the env's notifications reach this remote: `hear` was given.
  private let notified: Bool
  /// The observed places, one per path however many functions observe it.
  private var watches: [Watch] = []

  /// Creates the remote of an env.
  ///
  /// - Parameters:
  ///   - env: Sends one action of the env with its payload: `HostSide.call`, or anything else of that form.
  ///   - hear: When given, called once with the function that receives each notification from the env (the payload
  ///     of the visitor's action `changed`). Without it, `observe` throws.
  public init(
    _ env: @escaping @MainActor (_ action: String, _ payload: Any?) async throws -> Any?,
    hear: ((@escaping @MainActor @Sendable (Any?) -> Void) -> Void)? = nil
  ) {
    self.env = env
    notified = hear != nil
    hear?({ [weak self] changed in self?.heard(changed) })
  }

  /// Returns the node of the schema at the path, found by `key` among the children of each node: the whole schema for
  /// `[]`. The schema is requested with no payload.
  ///
  /// - Throws: `unknown` if no node is at the path.
  public func schema(_ path: [String] = []) async throws -> Any? {
    var node = try await env("schema", nil)
    for step in path {
      node = ((node as? [String: Any])?["children"] as? [Any])?.first { child in
        (child as? [String: Any])?["key"] as? String == step
      }
    }
    guard let node, !(node is NSNull) else { throw PortalError(code: "unknown") }
    return node
  }

  /// Returns the value at the path: everything for `[]`. The payload is the path.
  public func get(_ path: [String] = []) async throws -> Any? {
    try await env("get", path)
  }

  /// Sets the value at the path. The payload is `[path, value]`, with null for a nil value.
  public func set(_ path: [String], _ value: Any?) async throws {
    _ = try await env("set", [path, value ?? NSNull()] as [Any])
  }

  /// Calls the function at the path and returns its result. The payload is `[path]` without a payload, and
  /// `[path, payload]` with one.
  ///
  /// - Parameter payload: The payload, or nil for no payload. `NSNull()` is a null payload, which is sent.
  public func call(_ path: [String], _ payload: Any? = nil) async throws -> Any? {
    try await env("call", payload.map { [path, $0] as [Any] } ?? [path])
  }

  /// Calls `fn` with the value at the path, as `get` returns it, after each change at the path, above it or under it.
  ///
  /// All functions observing one place share one observation: `observe` is sent with `[path]` for the first one, and
  /// with `[path, true]` when the last one stops. A notification makes one read pending at each observed place that it
  /// touches. A place is read once at a time, and the notifications that arrive during a read make one more read
  /// pending after it. The value of a read is passed to the functions that were observing the place when the read
  /// began and have not stopped since. A read that fails passes nothing. `fn` is registered before the env replies to
  /// `observe`, so a read that a notification starts in the meantime passes its value to `fn` too.
  ///
  /// - Returns: The function that stops this observation: from the call on, `fn` receives nothing more. It returns
  ///   once the env has replied to `[path, true]`, when that is sent, and it never throws.
  /// - Throws: `unknown` if this remote receives no notifications, and then nothing is sent. The env's error if the
  ///   env rejects `observe`, and then nothing stays registered: no function waiting for that reply receives a value.
  public func observe(
    _ path: [String], _ fn: @escaping @MainActor (Any?) -> Void
  ) async throws -> @MainActor @Sendable () async -> Void {
    guard notified else {
      throw PortalError(code: "unknown", message: "this remote is not notified of changes: enter the env with openEnv")
    }
    let watch: Watch
    if let observed = watches.first(where: { $0.path == path }) {
      watch = observed
    } else {
      watch = Watch(path, started: Task { _ = try await env("observe", [path] as [Any]) })
      watches.append(watch)
    }
    let observer = Observer(fn)
    watch.observers.append(observer)
    do {
      try await watch.started.value
    } catch {
      watch.observers = []
      watches.removeAll { $0 === watch }
      throw error
    }
    return {
      guard watch.observers.contains(where: { $0 === observer }) else { return }
      watch.observers.removeAll { $0 === observer }
      guard watch.observers.isEmpty, self.watches.contains(where: { $0 === watch }) else { return }
      self.watches.removeAll { $0 === watch }
      _ = try? await self.env("observe", [watch.path, true] as [Any])
    }
  }

  /// Handles a notification of the env, whose payload is the path that changed. A payload that is not a list of names
  /// is ignored. Each observed place that the change touches gets a pending read, which starts unless a read of that
  /// place is running.
  private func heard(_ changed: Any?) {
    guard let changed = changed as? [String] else { return }
    for watch in watches where Self.along(watch.path, changed) {
      watch.owed = true
      guard !watch.reading else { continue }
      watch.reading = true
      Task { await read(watch) }
    }
  }

  /// Reads an observed place while a read is pending and a function observes it, and passes each value to the
  /// functions that were observing when the read began and still observe the place.
  private func read(_ watch: Watch) async {
    while watch.owed && !watch.observers.isEmpty {
      watch.owed = false
      let observers = watch.observers
      let value: Any?
      do {
        value = try await env("get", watch.path)
      } catch {
        continue
      }
      for observer in observers where watch.observers.contains(where: { $0 === observer }) { observer.fn(value) }
    }
    watch.reading = false
  }

  /// Returns true if the paths are the same, or one is above the other: every name that both paths have is equal.
  private static func along(_ one: [String], _ other: [String]) -> Bool {
    zip(one, other).allSatisfy { $0 == $1 }
  }

  /// One observed place: its path, the env's reply to `observe`, the functions observing it, whether a read is
  /// pending, and whether a read is running.
  @MainActor private final class Watch {
    let path: [String]
    let started: Task<Void, any Error>
    var observers: [Observer] = []
    var owed = false
    var reading = false

    init(_ path: [String], started: Task<Void, any Error>) {
      self.path = path
      self.started = started
    }
  }

  /// One function observing a place. Each call of `observe` adds its own, also with a function that already observes
  /// the place.
  @MainActor private final class Observer {
    let fn: @MainActor (Any?) -> Void

    init(_ fn: @escaping @MainActor (Any?) -> Void) {
      self.fn = fn
    }
  }
}

extension PortalsCore {
  /// Enters an env and returns its remote, which receives the env's notifications. The visitor provides the action
  /// `changed` along with `actions`, and `changed` passes the payload of each notification to the remote.
  ///
  /// - Parameters:
  ///   - actions: Actions for the host to call back. They must not include `changed`.
  ///   - timeout: How long to wait to be accepted. If nil, the default of `enter` applies.
  ///   - onClose: Called as `enter` calls it.
  /// - Returns: The remote, and the host side, whose `close()` leaves.
  /// - Throws: `failed` if `actions` includes `changed`, and then nothing is entered. Otherwise, what `enter` throws.
  public func openEnv(
    _ name: String, over ether: any PortalsEther, actions: VisitorActions = [:], timeout: Duration? = nil,
    onClose: (@MainActor (PortalError) -> Void)? = nil
  ) async throws -> (env: EnvRemote, host: HostSide) {
    guard actions["changed"] == nil else {
      throw PortalError(code: "failed", message: "actions must not include \"changed\": openEnv provides it")
    }
    let notices = Notices()
    var all = actions
    all["changed"] = { payload in
      notices.receive?(payload)
      return nil
    }
    let host: HostSide
    if let timeout {
      host = try await enter(name, over: ether, actions: all, timeout: timeout, onClose: onClose)
    } else {
      host = try await enter(name, over: ether, actions: all, onClose: onClose)
    }
    return (EnvRemote({ try await host.call($0, $1) }, hear: { notices.receive = $0 }), host)
  }
}

/// The function that receives the notifications of the remote that `openEnv` returns. The action `changed` exists
/// before the remote does, so it calls the function through this object, which the remote sets when it is created.
@MainActor private final class Notices {
  var receive: (@MainActor @Sendable (Any?) -> Void)?
}
