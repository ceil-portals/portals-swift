// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

/// An in-memory medium, for cores in one program: one core exposes over the medium, and each of the others enters
/// over an ether of the medium. A frame arrives one main-queue turn later, on the main actor.
@MainActor public final class LocalMedium: PortalsMedium {
  /// The callback of the core that hosts over the medium, while one does.
  fileprivate var arrived: (@MainActor (any PortalsEther, [UInt8]) -> Void)?

  public init() {}

  /// Returns a new ether of the medium, for a core that enters over it. The core that hosts over the medium gets
  /// `who` as the sender's identity.
  public func ether(who: String = "") -> any PortalsEther {
    let near = LocalEnd(who: ""), far = LocalEnd(who: who)
    near.other = far
    near.far = far
    far.other = near
    far.medium = self
    return near
  }

  public func host(
    arrived: @escaping @MainActor (any PortalsEther, [UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void
  ) {
    self.arrived = arrived
  }

  public func unhost() {
    arrived = nil
  }
}

/// One end of an in-memory ether. A frame sent on it arrives at the other end: at the core that attached that end,
/// or, while no core has, at the core that hosts over the medium of that end.
@MainActor final class LocalEnd: PortalsEther {
  let who: String
  weak var other: LocalEnd?
  /// The near end holds the far end, which the hosting core attaches only while a visitor it has accepted is active
  /// on it.
  var far: LocalEnd?
  /// The far end's medium.
  weak var medium: LocalMedium?
  private var receive: (@MainActor ([UInt8]) -> Void)?

  init(who: String) {
    self.who = who
  }

  func attach(receive: @escaping @MainActor ([UInt8]) -> Void, ended: @escaping @MainActor (String) -> Void) {
    self.receive = receive
  }

  func send(_ frame: [UInt8]) {
    DispatchQueue.main.async { MainActor.assumeIsolated { self.other?.take(frame) } }
  }

  func detach() {
    receive = nil
  }

  private func take(_ frame: [UInt8]) {
    if let receive { receive(frame) } else { medium?.arrived?(self, frame) }
  }
}
