// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

/// How a frame travels over Bluetooth LE: as packets, each one write or one notification. A packet is a first
/// byte, then at least one byte of the frame. In the first byte, bit 0x80 marks the last packet of the frame,
/// and the low seven bits are the packet's position in the frame, counting from 0 for the first packet.
public enum BlePackets {
  /// Splits a frame into packets of at most `room` bytes each.
  ///
  /// - Returns: The packets, or an empty array if the frame cannot be sent: if the frame is empty, if `room` is
  ///   less than 2, or if the frame needs more than 128 packets.
  public static func cut(_ frame: [UInt8], room: Int) -> [[UInt8]] {
    guard room >= 2 else { return [] }
    let pieces = stride(from: 0, to: frame.count, by: room - 1).map { frame[$0 ..< min($0 + room - 1, frame.count)] }
    guard pieces.count <= 128 else { return [] }
    return pieces.enumerated().map { place, piece in [UInt8(place) | (place == pieces.count - 1 ? 0x80 : 0)] + piece }
  }
}

/// A frame being joined from packets. A packet at position 0 begins a frame and drops an unfinished one. A
/// packet out of position, a packet that would make the frame longer than the capacity, and a packet with
/// nothing after its first byte drop the frame being joined, and packets are skipped until the next position 0.
public struct BleJoined {
  private let capacity: Int
  private var frame: [UInt8] = []
  /// The position of the next expected packet, or nil while packets are being skipped.
  private var due: Int?

  /// Creates a joiner for frames of up to `capacity` bytes.
  public init(capacity: Int) {
    self.capacity = capacity
  }

  /// Takes one packet.
  ///
  /// - Returns: The frame, if this packet completed one; otherwise nil.
  public mutating func take(_ packet: [UInt8]) -> [UInt8]? {
    let first = packet.first ?? 0  // an empty packet counts as one with nothing after its first byte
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
