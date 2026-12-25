// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

// JSON values as Foundation represents them, and the CBOR bytes a payload carries: null, true and false,
// integers, other numbers as 64-bit floats, strings, arrays, and maps with string keys.
//
// `maxDepth` is how many levels deep arrays and maps can be nested in a value. A byte string is one level, because it
// is read as an array. The other side decides how deep a payload is nested, so neither function is recursive, which
// would use the stack for each level. Swift does use the stack when it releases a value, about 256 bytes for each level.

/// Packs a value as the bytes of a payload. Every number is in its shortest form, because the other
/// side may compare bytes, and the keys of a map are sorted.
///
/// - Throws: `failed` if the value holds anything else, or is nested deeper than `maxDepth` levels.
func pack(_ value: Any, maxDepth: Int) throws -> [UInt8] {
  var out: [UInt8] = []
  func head(_ major: UInt8, _ number: UInt64) {
    let size = number < 24 ? 0 : number < 0x100 ? 1 : number < 0x1_0000 ? 2 : number < 0x1_0000_0000 ? 4 : 8
    out.append(major << 5 | (size == 0 ? UInt8(number) : UInt8(24 + size.trailingZeroBitCount)))
    out += withUnsafeBytes(of: number.bigEndian) { Array($0.suffix(size)) }
  }
  // The items left to write: the value itself, then those of each array and map around the next one, the innermost last.
  var open = [[value].makeIterator()]
  while var items = open.popLast() {
    guard let value = items.next() else { continue }
    open.append(items)
    if open.count > maxDepth, value is [Any] || value is [String: Any] {
      throw PortalError(code: "failed", message: "a value nested deeper than \(maxDepth) levels cannot be sent")
    }
    switch value {
    case is NSNull:
      out.append(0xF6)
    case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID():
      out.append(n.boolValue ? 0xF5 : 0xF4)
    case let n as NSNumber:
      if let whole = Int64(exactly: n) {
        if whole < 0 { head(1, UInt64(-1 - whole)) } else { head(0, UInt64(whole)) }
      } else if let whole = UInt64(exactly: n) {
        head(0, whole)
      } else {
        out.append(0xFB)
        out += withUnsafeBytes(of: n.doubleValue.bitPattern.bigEndian) { Array($0) }
      }
    case let text as String:
      head(3, UInt64(text.utf8.count))
      out += text.utf8
    case let list as [Any]:
      head(4, UInt64(list.count))
      open.append(list.makeIterator())
    case let map as [String: Any]:
      head(5, UInt64(map.count))
      open.append(map.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }.makeIterator())
    default:
      throw PortalError(code: "failed", message: "a value of type \(type(of: value)) cannot be sent")
    }
  }
  return out
}

/// An array or a map whose items are being read. A map has two items for each pair: the key, then its value.
private struct Container {
  let isMap: Bool, count: Int
  var items: [Any] = []

  /// The array or the map, once it has all of its items.
  var value: Any {
    guard isMap else { return items }
    var map: [String: Any] = [:]
    for at in stride(from: 0, to: count, by: 2) { map[items[at] as! String] = items[at + 1] }
    return map
  }
}

/// Unpacks the bytes of a payload as a value. It also reads a 32-bit float, and a byte string as an
/// array of integers.
///
/// - Throws: `failed` if the bytes hold anything else, or a value nested deeper than `maxDepth` levels.
func unpack(_ bytes: [UInt8], maxDepth: Int) throws -> Any {
  let unreadable = PortalError(code: "failed", message: "the payload cannot be read")
  var at = 0
  var open: [Container] = []  // the arrays and maps around the next item, the innermost last
  while true {
    guard at < bytes.count else { throw unreadable }
    let major = bytes[at] >> 5, info = bytes[at] & 31
    at += 1
    var number = UInt64(info)
    if info >= 24 {
      let size = info <= 27 ? 1 << Int(info - 24) : 0
      guard size > 0, bytes.count - at >= size else { throw unreadable }
      number = bytes[at ..< at + size].reduce(0) { $0 << 8 | UInt64($1) }
      at += size
    }
    // A length or a count can never exceed the number of bytes left.
    if (2...5).contains(major) && number > UInt64(bytes.count - at) { throw unreadable }
    if open.count == maxDepth, major == 2 || major == 4 || major == 5 { throw unreadable }
    var value: Any
    switch major {
    case 0:
      if let whole = Int(exactly: number) { value = whole } else { value = number }
    case 1:
      if let whole = Int(exactly: number) { value = -1 - whole } else { value = -1 - Double(number) }
    case 2, 3:
      let piece = bytes[at ..< at + Int(number)]
      at += piece.count
      if major == 2 { value = piece.map { Int($0) } } else { value = String(decoding: piece, as: UTF8.self) }
    case 4, 5:
      let container = Container(isMap: major == 5, count: major == 5 ? 2 * Int(number) : Int(number))
      if container.count > 0 {
        open.append(container)
        continue
      }
      value = container.value
    case 7 where info == 20: value = false
    case 7 where info == 21: value = true
    case 7 where info == 22: value = NSNull()
    case 7 where info == 26: value = Double(Float(bitPattern: UInt32(number)))
    case 7 where info == 27: value = Double(bitPattern: number)
    default: throw unreadable
    }
    // The item is complete, and so is each array and map that has all of its items with it.
    while var container = open.popLast() {
      if container.isMap, container.items.count.isMultiple(of: 2), !(value is String) { throw unreadable }  // a key
      container.items.append(value)
      if container.items.count < container.count {
        open.append(container)
        break
      }
      value = container.value
    }
    if open.isEmpty { return value }
  }
}
