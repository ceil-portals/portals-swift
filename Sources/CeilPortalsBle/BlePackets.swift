// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

/// How a frame travels over Bluetooth LE: as packets, each one write or one notification. A packet is a first
/// byte, then bytes of the frame, at least one. In the first byte, bit 0x80 says that the frame ends with this
/// packet, and the low seven bits are the packet's place in the frame: 0 for the first, one more for each next.
public enum BlePackets {
  /// The packets a frame leaves as, each of at most `room` bytes. Empty when it cannot leave: an empty frame,
  /// a room under 2, or more than 128 packets.
  public static func cut(_ frame: [UInt8], room: Int) -> [[UInt8]] {
    guard room >= 2 else { return [] }
    let pieces = stride(from: 0, to: frame.count, by: room - 1).map { frame[$0 ..< min($0 + room - 1, frame.count)] }
    guard pieces.count <= 128 else { return [] }
    return pieces.enumerated().map { place, piece in [UInt8(place) | (place == pieces.count - 1 ? 0x80 : 0)] + piece }
  }
}

/// A frame being joined from packets. A packet with place 0 begins a frame and drops one that was unfinished.
/// A packet out of its place, one that would make the frame longer than the capacity, and one with nothing
/// after its first byte drop the frame being joined, and packets are passed over until the next place 0.
public struct BleJoined {
  private let capacity: Int
  private var frame: [UInt8] = []
  /// The place of the packet due next. nil while packets are passed over.
  private var due: Int?

  /// `capacity`: the largest frame taken.
  public init(capacity: Int) {
    self.capacity = capacity
  }

  /// Takes one packet. The frame, when this packet ended one.
  public mutating func take(_ packet: [UInt8]) -> [UInt8]? {
    let first = packet.first ?? 0  // an empty packet is one with nothing after its first byte
    let place = Int(first & 0x7F)
    if place == 0 { (frame, due) = ([], 0) }
    guard place == due, packet.count > 1, frame.count + packet.count - 1 <= capacity else {
      (frame, due) = ([], nil)
      return nil
    }
    frame += packet.dropFirst()
    guard first & 0x80 != 0 else {
      due = place + 1
      return nil
    }
    defer { (frame, due) = ([], nil) }
    return frame
  }
}
