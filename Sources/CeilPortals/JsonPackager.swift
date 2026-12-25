// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CPortals
import CPortalsJson

/// Converts frames to and from JSON text, as defined by the paradigm, for an ether whose medium carries text. The core
/// reads and writes every frame as bytes, so such an ether packs each frame that is passed to `send` into text, and
/// unpacks received text into the frame that it passes to `receive`. The conversion is done by the C library's
/// `portals_json.c`, which uses no heap. Both functions are safe to call from any thread.
public enum JsonPackager {
  /// Packs a frame that the core passed to `send` into JSON text. A reply whose payload has no JSON form is packed as
  /// an error reply instead, with the code `failed` and the message `the value has no JSON form`.
  ///
  /// - Returns: The text, or nil if the frame has no JSON form. That is the case if the bytes are not a frame of
  ///   version 1, or if the name or the payload of a call in the frame has no JSON form.
  public static func pack(_ frame: [UInt8]) -> String? {
    let text = frame.withUnsafeBufferPointer { frame in
      convert(
        portal_bytes(at: frame.baseAddress, length: frame.count), capacity: 15 * frame.count, portal_frame_to_json)
    }
    return text.map { String(decoding: $0, as: UTF8.self) }
  }

  /// Unpacks a frame that was received as JSON text into the frame to pass to `receive`. A part of the frame that
  /// cannot be read, such as a `sync` that is not a number, becomes bytes that the core cannot read, at the same
  /// position, so the core applies the paradigm's rules to that part. A payload is not such a part: if it is nested
  /// deeper than the `maxDepth` of the core, or holds a number too large for a 64-bit float, only its call fails, with
  /// `failed`, and the connection stays open.
  ///
  /// An object with the key `v` is a frame of another version, whatever the value of the key is. The result then has
  /// the two ids of the frame and nothing else, and the core reads it as a frame of another version.
  ///
  /// - Returns: The frame, or nil if the text is not a frame. That is the case if the text is not JSON or not an
  ///   object, if it is nested deeper than 1,024 levels, if its `from` or `to` is not an id, or if it has neither `v`
  ///   nor exactly one of `queue` and `error`.
  public static func unpack(_ text: String) -> [UInt8]? {
    var text = text
    return text.withUTF8 { text in
      convert(portal_bytes(at: text.baseAddress, length: text.count), capacity: 3 * text.count, portal_json_to_frame)
    }
  }
}

/// Runs one of the conversion functions in `portals_json.c` with an output buffer of `capacity` bytes, the size of the
/// largest possible result for the input: 15 bytes of text for each byte of a frame, and 3 bytes of a frame for each
/// byte of text. These factors are `PORTAL_JSON_TEXT_SIZE` and `PORTAL_JSON_FRAME_SIZE` in `portals_json.h`, which are
/// macros that Swift does not import.
///
/// - Returns: The result, or nil if the conversion returns false.
private func convert(
  _ input: portal_bytes, capacity: Int, _ conversion: (portal_bytes, UnsafeMutablePointer<portal_writer>?) -> Bool
) -> [UInt8]? {
  var converted = false
  let output = [UInt8](unsafeUninitializedCapacity: capacity) { buffer, count in
    var writer = portal_writer(bytes: buffer.baseAddress, capacity: buffer.count, length: 0)
    converted = conversion(input, &writer) && writer.length <= buffer.count
    count = converted ? writer.length : 0
  }
  return converted ? output : nil
}
