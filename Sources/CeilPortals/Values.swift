// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

// JSON values as Foundation represents them, and the CBOR bytes a payload carries: null, true and false,
// integers, other numbers as 64-bit floats, strings, arrays, and maps with string keys.

/// How many levels deep arrays and maps can be nested in a value, as in the JSON packager. A byte string is one level,
/// because it is read as an array. Both directions use the stack for each level, and the other side decides how deep a
/// payload is nested.
private let maxDepth = 64

/// Packs a value as the bytes of a payload. Every number is in its shortest form, because the other
/// side may compare bytes, and the keys of a map are sorted.
///
/// - Throws: `failed` if the value holds anything else, or is nested deeper than 64 levels.
func pack(_ value: Any) throws -> [UInt8] {
  var out: [UInt8] = []
  try write(value, into: &out, depth: 0)
  return out
}

private func write(_ value: Any, into out: inout [UInt8], depth: Int) throws {
  func head(_ major: UInt8, _ number: UInt64) {
    let size = number < 24 ? 0 : number < 0x100 ? 1 : number < 0x1_0000 ? 2 : number < 0x1_0000_0000 ? 4 : 8
    out.append(major << 5 | (size == 0 ? UInt8(number) : UInt8(24 + size.trailingZeroBitCount)))
    out += withUnsafeBytes(of: number.bigEndian) { Array($0.suffix(size)) }
  }
  if depth == maxDepth, value is [Any] || value is [String: Any] {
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
    for item in list { try write(item, into: &out, depth: depth + 1) }
  case let map as [String: Any]:
    head(5, UInt64(map.count))
    for (key, item) in map.sorted(by: { $0.key < $1.key }) {
      try write(key, into: &out, depth: depth + 1)
      try write(item, into: &out, depth: depth + 1)
    }
  default:
    throw PortalError(code: "failed", message: "a value of type \(type(of: value)) cannot be sent")
  }
}

/// Unpacks the bytes of a payload as a value. It also reads a 32-bit float, and a byte string as an
/// array of integers.
///
/// - Throws: `failed` if the bytes hold anything else, or a value nested deeper than 64 levels.
func unpack(_ bytes: [UInt8]) throws -> Any {
  var at = 0
  return try read(bytes, &at, depth: 0)
}

private func read(_ bytes: [UInt8], _ at: inout Int, depth: Int) throws -> Any {
  let unreadable = PortalError(code: "failed", message: "the payload cannot be read")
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
  if depth == maxDepth, major == 2 || major == 4 || major == 5 { throw unreadable }
  switch major {
  case 0:
    if let whole = Int(exactly: number) { return whole }
    return number
  case 1:
    if let whole = Int(exactly: number) { return -1 - whole }
    return -1 - Double(number)
  case 2:
    let piece = bytes[at ..< at + Int(number)]
    at += piece.count
    return piece.map { Int($0) }
  case 3:
    let piece = bytes[at ..< at + Int(number)]
    at += piece.count
    return String(decoding: piece, as: UTF8.self)
  case 4:
    return try (0 ..< number).map { _ in try read(bytes, &at, depth: depth + 1) }
  case 5:
    var map: [String: Any] = [:]
    for _ in 0 ..< number {
      guard let key = try read(bytes, &at, depth: depth + 1) as? String else { throw unreadable }
      map[key] = try read(bytes, &at, depth: depth + 1)
    }
    return map
  case 7 where info == 20: return false
  case 7 where info == 21: return true
  case 7 where info == 22: return NSNull()
  case 7 where info == 26: return Double(Float(bitPattern: UInt32(number)))
  case 7 where info == 27: return Double(bitPattern: number)
  default: throw unreadable
  }
}
