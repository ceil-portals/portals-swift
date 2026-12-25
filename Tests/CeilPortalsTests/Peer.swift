// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CeilPortals
import Foundation

/// An in-memory medium whose peers are played by the test (see `Peer`).
@MainActor final class PeerMedium: PortalsMedium {
  fileprivate var arrived: (@MainActor (any PortalsEther, [UInt8]) -> Void)?
  /// Ends the medium, while a core hosts over it.
  private(set) var end: (@MainActor (String) -> Void)?

  func host(
    arrived: @escaping @MainActor (any PortalsEther, [UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) {
    (self.arrived, end) = (arrived, ended)
  }

  func unhost() {
    (arrived, end) = (nil, nil)
  }
}

/// A peer of a core, played by the test over a separate ether: a visitor that enters what the core exposes, or the
/// host of a name that the core enters. The test decides which frames the peer sends.
@MainActor final class Peer: PortalsEther {
  /// The identity that the ether reports with each frame. A test can change it between two frames.
  var who: String
  /// Whether the core can send to the peer only in the response to a frame. The ether then carries at most one frame in
  /// return for each frame of the peer, and drops every other one.
  let onlyResponds: Bool
  private var isRequestOpen = false
  private let medium: PeerMedium
  private var receive: (@MainActor ([UInt8]) -> Void)?
  /// Ends the ether, while a core has attached it.
  private(set) var end: (@MainActor (String) -> Void)?
  /// Called when the ether is released.
  var onRelease: (@MainActor () -> Void)?
  /// The frames that the core has sent to the peer, in order.
  private(set) var sent: [[UInt8]] = []
  /// The index of the last entry that the peer has accepted from the core, by connection.
  private var accepted: [String: Int] = [:]

  init(who: String = "", on medium: PeerMedium, onlyResponds: Bool = false) {
    self.who = who
    self.medium = medium
    self.onlyResponds = onlyResponds
  }

  deinit {
    if let onRelease { MainActor.assumeIsolated(onRelease) }
  }

  /// Whether a core has attached the peer's ether.
  var isAttached: Bool { receive != nil }

  /// The newest frame that the core has sent to the peer, as a JSON object.
  var newest: [String: Any]? {
    sent.last.flatMap(JsonPackager.pack).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
      as? [String: Any]
  }

  func attach(receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    (self.receive, end) = (receive, ended)
  }

  func send(_ frame: [UInt8]) {
    guard !onlyResponds || isRequestOpen else { return }
    isRequestOpen = false
    sent.append(frame)
  }

  func detach() {
    (receive, end) = (nil, nil)
  }

  /// Passes a frame to the core that attached the peer's ether, or else to the core that hosts over the medium. The
  /// core has then read the frame, and responds at the end of the run.
  func pass(_ frame: [UInt8]) {
    isRequestOpen = true
    if let receive { receive(frame) } else { medium.arrived?(self, frame) }
  }

  /// Passes a frame to the core, and returns after the end of the run: the core has then sent every frame that does not
  /// wait for an action.
  func deliver(_ frame: [UInt8]) async {
    pass(frame)
    await Task.yield()
    isRequestOpen = false
  }

  /// Accepts the core that is entering, as the host of the name. Returns once the core has acknowledged it: until then,
  /// `nextFrame` would number the host's entries from 1 again.
  func accept(_ entering: Task<HostSide, any Error>) async throws -> HostSide {
    await until { newest != nil }
    nextFrame([["reply": 1]]).map(pass)
    let side = try await entering.value
    await until { newest?["sync"] as? Int == 1 }
    return side
  }

  /// Returns the first frame of a connection to `name`, with the visitor id `id`.
  func enterFrame(_ name: String, id: String) -> [UInt8] {
    pack(["from": id, "to": name, "sync": 0, "queue": [["index": 1, "call": "@enter"]]])
  }

  /// Returns the ended frame for the connection that the core's newest frame belongs to: the peer leaves, or ends the
  /// connection with another error. Returns nil if the core has sent nothing.
  func leaveFrame(_ error: [String: String] = ["code": "gone", "message": "left"]) -> [UInt8]? {
    guard let newest, let from = newest["from"], let to = newest["to"] else { return nil }
    return pack(["from": to, "to": from, "error": error])
  }

  /// Returns the frame that comes next, by the rules, in the connection that the core's newest frame belongs to: it
  /// acknowledges the core's entries, and carries `entries`, which are written without their indexes. Returns nil if
  /// the core has sent nothing, or if its newest frame is the ended frame.
  ///
  /// - Parameters:
  ///   - acknowledging: False for a frame that was sent before the core's newest entries arrived.
  ///   - chosen: The `sync` of the frame, if it is not the one that the rules require.
  func nextFrame(
    _ entries: [[String: Any]] = [], acknowledging: Bool = true, sync chosen: Int? = nil
  ) -> [UInt8]? {
    guard let newest, let queue = newest["queue"] as? [[String: Any]], let from = newest["from"] as? String,
      let to = newest["to"] as? String, let known = newest["sync"] as? Int
    else { return nil }
    let sync = chosen ?? (acknowledging ? queue.last?["index"] as? Int : nil) ?? accepted["\(from) \(to)"] ?? 0
    accepted["\(from) \(to)"] = sync
    let numbered = entries.enumerated().map { position, entry in entry.merging(["index": known + 1 + position]) { $1 } }
    return pack(["from": to, "to": from, "sync": sync, "queue": numbered])
  }

  private func pack(_ frame: [String: Any]) -> [UInt8] {
    let text = try! JSONSerialization.data(withJSONObject: frame, options: .sortedKeys)
    return JsonPackager.unpack(String(decoding: text, as: UTF8.self))!
  }
}
