// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import Foundation

/// A space with the five actions of the space type, `observe` included, as the README of the TypeScript space library
/// describes them. It keeps each observer by its connection, with the paths that the connection observes, and after
/// each change it calls `changed` with the path that changed on every observer of that path, of a path above it or of
/// a path under it, the caller included. An observer whose notification fails with `gone` or `unknown` is removed.
///
/// Its values are `celsius`, 21.5, `target`, 18, and `limits`, an object of `low`, 5, and `high`, 30. `target` and both
/// limits can be set to a number. Its functions are `nudge`, which moves `target` up by its payload, a number, and
/// returns the new target; `reset`, which sets `target` to 18; and `echo`, which returns its payload. It records every
/// call it receives, for a test to read.
@MainActor final class ObservedSpace {
  /// The values, by name.
  private(set) var values: [String: Any] = ["celsius": 21.5, "target": 18, "limits": ["low": 5, "high": 30]]
  /// The calls received, in order, each as its action and its payload as JSON, such as `get ["celsius"]`.
  private(set) var received: [String] = []
  /// The number of notifications whose call of `changed` returned.
  private(set) var notified = 0
  /// While true, a `get` waits for `release()` before it returns the value that it read when it arrived.
  var holding = false
  /// Whether `observe` is rejected with `unknown`, as a space without it rejects it. The call is still recorded.
  private let refusesObserve: Bool
  private var observers: [ObjectIdentifier: (visitor: Visitor, paths: [[String]])] = [:]
  private var waiting: [CheckedContinuation<Void, Never>] = []

  init(refusesObserve: Bool = false) {
    self.refusesObserve = refusesObserve
  }

  /// The number of `get` calls received.
  var gets: Int { received.filter { $0.hasPrefix("get ") }.count }

  static let schema: [String: Any] = [
    "type": "object",
    "children": [
      ["key": "celsius", "type": "number", "meta": ["description": "the temperature", "unit": "celsius"]],
      ["key": "target", "type": "number", "meta": ["writable": true]],
      [
        "key": "limits", "type": "object",
        "children": [
          ["key": "low", "type": "number", "meta": ["writable": true]],
          ["key": "high", "type": "number", "meta": ["writable": true]],
        ] as [[String: Any]],
      ],
      ["key": "nudge", "type": "function", "meta": ["description": "moves the target up, and returns the new target"]],
      ["key": "reset", "type": "function"],
      ["key": "echo", "type": "function"],
    ] as [[String: Any]],
  ]

  var actions: Actions {
    [
      "schema": { payload, _ in
        self.record("schema", payload)
        return Self.schema
      },
      "get": { payload, _ in
        self.record("get", payload)
        guard let path = payload as? [String], let value = self.value(at: path) else {
          throw PortalError(code: "unknown")
        }
        if self.holding { await withCheckedContinuation { self.waiting.append($0) } }
        return value
      },
      "set": { payload, _ in
        self.record("set", payload)
        guard let asked = payload as? [Any], asked.count == 2, let path = asked[0] as? [String],
          self.value(at: path) != nil
        else { throw PortalError(code: "unknown") }
        guard [["target"], ["limits", "low"], ["limits", "high"]].contains(path) else {
          throw PortalError(code: "denied")
        }
        guard asked[1] is Int || asked[1] is Double else { throw PortalError(code: "failed") }
        self.change(path, to: asked[1])
        return nil
      },
      "call": { payload, _ in
        self.record("call", payload)
        guard let asked = payload as? [Any], (1...2).contains(asked.count), let path = asked[0] as? [String] else {
          throw PortalError(code: "unknown")
        }
        let given = asked.count == 2 ? asked[1] : nil
        switch path {
        case ["nudge"]:
          guard let degrees = given, degrees is Int || degrees is Double, let by = degrees as? NSNumber else {
            throw PortalError(code: "failed", message: "the payload does not match the expected type")
          }
          let target = (self.values["target"] as? NSNumber)?.doubleValue ?? 0
          self.change(["target"], to: target + by.doubleValue)
          return self.values["target"]
        case ["reset"]:
          self.change(["target"], to: 18)
          return nil
        case ["echo"]: return given
        default: throw PortalError(code: self.value(at: path) == nil ? "unknown" : "denied")
        }
      },
      "observe": { payload, visitor in
        self.record("observe", payload)
        if self.refusesObserve { throw PortalError(code: "unknown") }
        guard let asked = payload as? [Any], (1...2).contains(asked.count), let path = asked[0] as? [String],
          self.value(at: path) != nil, asked.count == 1 || asked[1] is Bool
        else { throw PortalError(code: "unknown") }
        let id = ObjectIdentifier(visitor)
        var paths = (self.observers[id]?.paths ?? []).filter { $0 != path }
        if asked.count == 1 || asked[1] as? Bool == false { paths.append(path) }
        self.observers[id] = paths.isEmpty ? nil : (visitor, paths)
        return nil
      },
    ]
  }

  /// Changes the value at the path, as the space's own code does, and notifies the observers of the change.
  func change(_ path: [String], to value: Any) {
    values = Self.placing(value, at: path[...], in: values) as? [String: Any] ?? values
    for (id, observer) in observers
    where observer.paths.contains(where: { observed in zip(observed, path).allSatisfy { $0 == $1 } }) {
      Task {
        do {
          _ = try await observer.visitor.call("changed", path)
          notified += 1
        } catch let error as PortalError where error.code == "gone" || error.code == "unknown" {
          observers[id] = nil
        } catch {}
      }
    }
  }

  /// Lets every waiting `get` return, and stops holding the next ones.
  func release() {
    holding = false
    let waiting = self.waiting
    self.waiting = []
    for get in waiting { get.resume() }
  }

  private func record(_ action: String, _ payload: Any?) {
    received.append("\(action) \(json(payload))")
  }

  /// The value at the path, or nil if there is none.
  private func value(at path: [String]) -> Any? {
    path.reduce(values as Any?) { ($0 as? [String: Any])?[$1] }
  }

  /// `value` at the path in `host`, with an object created in place of anything else along the path.
  private static func placing(_ value: Any, at path: ArraySlice<String>, in host: Any?) -> Any {
    guard let name = path.first else { return value }
    var object = host as? [String: Any] ?? [:]
    object[name] = placing(value, at: path.dropFirst(), in: object[name])
    return object
  }
}

/// The actions of a thermostat space, whose values are `celsius`, 21.5, and `target`, 18.
@MainActor func thermostat() -> Actions {
  [
    "schema": { _, _ in
      [
        "type": "object",
        "children": [
          ["key": "celsius", "type": "number", "meta": ["description": "the temperature", "unit": "celsius"]],
          ["key": "target", "type": "number"],
        ],
      ] as [String: Any]
    },
    "get": { _, _ in ["celsius": 21.5, "target": 18] as [String: Any] },
  ]
}
