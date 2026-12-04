// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

/// A medium in memory, for cores in one program: one exposes over the medium, and each of the others enters over an
/// ether of it. A frame arrives a turn later, on the main actor.
@MainActor public final class LocalMedium: PortalsMedium {
  /// The core that hosts over the medium, while one does.
  fileprivate var arrived: (@MainActor (any PortalsEther, [UInt8]) -> Void)?

  public init() {}

  /// A new ether of the medium, for a core that enters over it. The medium says the far side is `who`.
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

/// One end of an ether in memory. A frame sent on it arrives at the other end: to the core that attached that end,
/// or, while none has, to the core that hosts over the medium of that end.
@MainActor final class LocalEnd: PortalsEther {
  let who: String
  weak var other: LocalEnd?
  /// The near end keeps the far end, which the hosting core attaches only while a visitor stands on it.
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
