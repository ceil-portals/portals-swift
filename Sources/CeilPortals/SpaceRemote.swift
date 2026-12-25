// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

/// The visitor's side of a space: the actions `schema`, `get`, `set`, `call` and `observe` of the space type, each at a
/// path. A path is a list of property names from the space down, and `[]` is the space itself. Errors of the space are
/// thrown unchanged.
///
/// `observe` depends on the space's change notifications: the space calls the visitor's action `changed` with the path
/// of each change. `PortalsCore.openSpace` enters a space with that action and returns a remote that receives them.
@MainActor public final class SpaceRemote {
  private let space: @MainActor (_ action: String, _ payload: Any?) async throws -> Any?
  /// True if `subscribe` was passed, so that this remote receives the space's notifications.
  private let notified: Bool
  /// One observation for each observed path, however many functions observe it.
  private var observations: [Observation] = []

  /// Creates the remote of a space.
  ///
  /// - Parameters:
  ///   - space: Sends one action of the space with its payload: `HostSide.call`, or anything else of that form.
  ///   - subscribe: Called once with the function that receives each notification from the space (the payload of the
  ///     visitor's action `changed`). If nil, `observe` throws.
  public init(
    _ space: @escaping @MainActor (_ action: String, _ payload: Any?) async throws -> Any?,
    subscribe: ((@escaping @MainActor @Sendable (Any?) -> Void) -> Void)? = nil
  ) {
    self.space = space
    notified = subscribe != nil
    subscribe?({ [weak self] changed in self?.handleNotification(changed) })
  }

  /// Returns the node of the schema at the path, found by `key` among the children of each node: the whole schema for
  /// `[]`. The schema is requested with no payload.
  ///
  /// - Throws: `unknown` if no node is at the path.
  public func schema(_ path: [String] = []) async throws -> Any? {
    var node = try await space("schema", nil)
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
    try await space("get", path)
  }

  /// Sets the value at the path. The payload is `[path, value]`, with null for a nil value.
  public func set(_ path: [String], _ value: Any?) async throws {
    _ = try await space("set", [path, value ?? NSNull()] as [Any])
  }

  /// Calls the function at the path and returns its result. The payload is `[path]` without a payload, and
  /// `[path, payload]` with one.
  ///
  /// - Parameter payload: The payload, or nil for no payload. `NSNull()` is a null payload, which is sent.
  public func call(_ path: [String], _ payload: Any? = nil) async throws -> Any? {
    try await space("call", payload.map { [path, $0] as [Any] } ?? [path])
  }

  /// Calls `fn` with the value at the path, as `get` returns it, after each change at the path, above it or under it.
  ///
  /// All functions observing one path share one observation: `observe` is sent with `[path]` for the first one, and
  /// with `[path, true]` when the last one stops. A notification makes one read pending for each observed path that the
  /// change affects. Only one read of a path runs at a time, and the notifications that arrive during a read make one
  /// more read pending after it. The value of a read is passed to the functions that were observing the path when the
  /// read began and have not stopped since. A read that fails passes nothing. `fn` is registered before the space
  /// replies to `observe`, so a read that a notification starts in the meantime passes its value to `fn` too.
  ///
  /// - Returns: The function that stops `fn` from observing: once it is called, `fn` receives nothing more. It returns
  ///   once the space has replied to `[path, true]`, when that is sent, and it never throws.
  /// - Throws: `unknown` if this remote receives no notifications, and then nothing is sent. The space's error if the
  ///   space rejects `observe`, and then nothing stays registered: no function waiting for that reply receives a value.
  public func observe(
    _ path: [String], _ fn: @escaping @MainActor (Any?) -> Void
  ) async throws -> @MainActor @Sendable () async -> Void {
    guard notified else {
      throw PortalError(
        code: "unknown", message: "this remote is not notified of changes: enter the space with openSpace")
    }
    let observation: Observation
    if let existing = observations.first(where: { $0.path == path }) {
      observation = existing
    } else {
      observation = Observation(path, started: Task { _ = try await space("observe", [path] as [Any]) })
      observations.append(observation)
    }
    let callback = Callback(fn)
    observation.callbacks.append(callback)
    do {
      try await observation.started.value
    } catch {
      observation.callbacks = []
      observations.removeAll { $0 === observation }
      throw error
    }
    return {
      guard observation.callbacks.contains(where: { $0 === callback }) else { return }
      observation.callbacks.removeAll { $0 === callback }
      guard observation.callbacks.isEmpty, self.observations.contains(where: { $0 === observation }) else { return }
      self.observations.removeAll { $0 === observation }
      _ = try? await self.space("observe", [observation.path, true] as [Any])
    }
  }

  /// Handles a notification of the space, whose payload is the path that changed. A payload that is not a list of names
  /// is ignored. Each observed path that the change affects gets a pending read, which starts unless a read of that
  /// path is running.
  private func handleNotification(_ changed: Any?) {
    guard let changed = changed as? [String] else { return }
    for observation in observations where Self.overlap(observation.path, changed) {
      observation.readPending = true
      guard !observation.reading else { continue }
      observation.reading = true
      Task { await read(observation) }
    }
  }

  /// Reads the value at an observed path while a read is pending and a function observes the path, and passes each
  /// value to the functions that were observing when the read began and still observe the path.
  private func read(_ observation: Observation) async {
    while observation.readPending && !observation.callbacks.isEmpty {
      observation.readPending = false
      let callbacks = observation.callbacks
      let value: Any?
      do {
        value = try await space("get", observation.path)
      } catch {
        continue
      }
      for callback in callbacks where observation.callbacks.contains(where: { $0 === callback }) { callback.fn(value) }
    }
    observation.reading = false
  }

  /// Returns true if the paths are the same, or one is above the other: every name that both paths have is equal.
  private static func overlap(_ one: [String], _ other: [String]) -> Bool {
    zip(one, other).allSatisfy { $0 == $1 }
  }

  /// One observation: its path, the space's reply to `observe`, the functions observing the path, whether a read is
  /// pending, and whether a read is running.
  @MainActor private final class Observation {
    let path: [String]
    let started: Task<Void, any Error>
    var callbacks: [Callback] = []
    var readPending = false
    var reading = false

    init(_ path: [String], started: Task<Void, any Error>) {
      self.path = path
      self.started = started
    }
  }

  /// One function observing a path. Each call of `observe` adds its own, also with a function that already observes
  /// the path.
  @MainActor private final class Callback {
    let fn: @MainActor (Any?) -> Void

    init(_ fn: @escaping @MainActor (Any?) -> Void) {
      self.fn = fn
    }
  }
}

extension PortalsCore {
  /// Enters a space and returns its remote, which receives the space's notifications. The visitor provides the action
  /// `changed` along with `actions`, and `changed` passes the payload of each notification to the remote.
  ///
  /// - Parameters:
  ///   - actions: Actions for the host to call back. They must not include `changed`.
  ///   - timeout: How long to wait to be accepted. If nil, the default of `open` applies.
  ///   - onClose: Called as `open` calls it.
  /// - Returns: The remote, and the host side, whose `close()` closes the connection.
  /// - Throws: `failed` if `actions` includes `changed`, and then nothing is entered. Otherwise, what `open` throws.
  public func openSpace(
    _ name: String, over ether: any PortalsEther, description: String = "", type: String? = nil,
    actions: VisitorActions = [:], timeout: Duration? = nil, onClose: (@MainActor (PortalError) -> Void)? = nil
  ) async throws -> (remote: SpaceRemote, host: HostSide) {
    guard actions["changed"] == nil else {
      throw PortalError(code: "failed", message: "actions must not include \"changed\": openSpace provides it")
    }
    let notifications = Notifications()
    var all = actions
    all["changed"] = { payload in
      notifications.handler?(payload)
      return nil
    }
    let host: HostSide
    if let timeout {
      host = try await open(
        name, over: ether, description: description, type: type, actions: all, timeout: timeout, onClose: onClose)
    } else {
      host = try await open(name, over: ether, description: description, type: type, actions: all, onClose: onClose)
    }
    return (SpaceRemote({ try await host.call($0, $1) }, subscribe: { notifications.handler = $0 }), host)
  }
}

/// The function that receives the notifications of the remote that `openSpace` returns. The action `changed` exists
/// before the remote does, so it calls the function through this object, which the remote sets when it is created.
@MainActor private final class Notifications {
  var handler: (@MainActor @Sendable (Any?) -> Void)?
}
