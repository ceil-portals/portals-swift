// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

// What the fuzz tests share: the paradigm's test cases, the generator that mutates them, and the random numbers of the
// cores under test. Every generator starts from a fixed seed, so each run makes the same inputs, and a failure can be
// repeated. A failed test prints the input. If an input ends the process, no test can print it: lower `FUZZ_INPUTS`
// until the run passes, and the next input is the cause.

@testable import CeilPortals
import Foundation
import XCTest

/// The number of inputs of each fuzz test, at least 1: the environment variable `FUZZ_INPUTS`, or 20,000. The sequence
/// test makes a tenth of that number of frames. A higher number adds inputs after the same first ones.
let fuzzInputs = max(1, ProcessInfo.processInfo.environment["FUZZ_INPUTS"].flatMap { Int($0) } ?? 20_000)

/// One test case: its bytes, and its fields, which are the positions of the bytes that state a length, a count or a
/// number. A test case of the paradigm also has its group in the paradigm's file, such as `valid`, and its name.
struct Case {
  let bytes: [UInt8], fields: [Int]
  var group = "", name = ""
}

/// The paradigm's test cases, read from `examples.json` and `examples.txt` in the paradigm's repository: the folder
/// named by the environment variable `PARADIGM`, or else the folder `portals-paradigm` next to this repository.
struct Cases {
  /// The valid frames, the frames of another version, and the byte strings that are not frames.
  private(set) var frames: [Case] = []
  /// The same frames and byte strings, from `examples.txt`. Their groups are `valid`, `other` and `drop`.
  private(set) var lines: [Case] = []
  /// The valid and the invalid frames, as JSON text.
  private(set) var texts: [Case] = []
  /// The payloads of the valid frames and of the replies to `@describe`, and one value of each other kind.
  private(set) var payloads = [
    "8a01203819fbbff8000000000000fa3fc00000f4f5f643010203a16161816162",
    "841bffffffffffffffff3bffffffffffffffff1b000000010000000060",
  ].map { Case(packed: Cases.bytes(hex: $0)) }

  init() throws {
    let sibling = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("portals-paradigm")
    let paradigm = ProcessInfo.processInfo.environment["PARADIGM"].map { URL(fileURLWithPath: $0) } ?? sibling
    let examples = try JSONSerialization.jsonObject(
      with: Data(contentsOf: paradigm.appendingPathComponent("examples.json"))) as? [String: Any]
    let groups = try XCTUnwrap(examples?["frames"] as? [String: [[String: Any]]])
    let described = try XCTUnwrap((examples?["payloads"] as? [String: Any])?["valid"] as? [[String: Any]])
    for kind in ["valid", "invalid", "another", "dropped"] {
      for example in try XCTUnwrap(groups[kind]) {
        let name = example["name"] as? String ?? ""
        if let packed = example["bytes"] as? String {
          frames.append(Case(packed: Self.bytes(hex: packed), group: kind, name: name))
        }
        guard let frame = example["frame"] else { continue }
        let text = [UInt8](try JSONSerialization.data(withJSONObject: frame, options: .sortedKeys))
        let digits = text.indices.filter { (0x30 ... 0x39).contains(text[$0]) }
        texts.append(Case(bytes: text, fields: digits, group: kind, name: name))
        let entries = (frame as? [String: Any])?["queue"] as? [[String: Any]] ?? []
        payloads += try entries.compactMap { $0["payload"] }.map { Case(packed: try pack($0, maxDepth: 64)) }
      }
    }
    payloads += try described.compactMap { $0["payload"] }.map { Case(packed: try pack($0, maxDepth: 64)) }
    let file = try String(contentsOf: paradigm.appendingPathComponent("examples.txt"), encoding: .utf8)
    // The first line that is not a comment states the version of the frames.
    lines = file.split(separator: "\n").filter { !$0.hasPrefix("#") }.dropFirst().map { line in
      let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
      return Case(packed: Self.bytes(hex: parts[1]), group: parts[0], name: parts[2])
    }
  }

  private static func bytes(hex digits: String) -> [UInt8] {
    let digits = Array(digits)
    return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0 ..< $0 + 2]), radix: 16)! }
  }
}

extension Case {
  /// A test case in CBOR. Its fields are the heads of its items, up to the first one that is not well-formed. An entry
  /// and a payload are items inside a byte string, so the scan continues inside one.
  init(packed: [UInt8], group: String = "", name: String = "") {
    var fields: [Int] = [], at = 0
    while at < packed.count {
      let type = packed[at] >> 5, info = Int(packed[at] & 31), size = info < 24 ? 0 : 1 << (info & 3)
      guard info < 28, at + size < packed.count else { break }
      let number = size == 0 ? info : packed[at + 1 ... at + size].reduce(0) { $0 << 8 | Int($1) }
      fields.append(at)
      at += 1 + size + (type == 3 ? number : 0)
    }
    self.init(bytes: packed, fields: fields, group: group, name: name)
  }
}

/// The source of every choice that a fuzz test makes: SplitMix64, whose numbers depend only on the seed.
struct Generator: RandomNumberGenerator {
  private(set) var state: UInt64

  init(seed: UInt64) {
    state = seed
  }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var mixed = state
    mixed = (mixed ^ mixed >> 30) &* 0xBF58_476D_1CE4_E5B9
    mixed = (mixed ^ mixed >> 27) &* 0x94D0_49BB_1331_11EB
    return mixed ^ mixed >> 31
  }

  /// Returns one of the cases with one to three mutations. Each is a flipped bit, a cut end, a changed field, up to 8
  /// inserted bytes, another case joined to the end, or the end of another case joined at the same position.
  mutating func mutated(_ cases: [Case]) -> [UInt8] {
    let original = cases.randomElement(using: &self)!
    var bytes = original.bytes
    for _ in 1 ... Int.random(in: 1 ... 3, using: &self) {
      let other = cases.randomElement(using: &self)!.bytes
      let at = Int.random(in: 0 ... bytes.count, using: &self), length = Int.random(in: 1 ... 8, using: &self)
      switch Int.random(in: 0 ..< 6, using: &self) {
      case 0: if at < bytes.count { bytes[at] ^= 1 << UInt8(length - 1) }
      case 1: bytes.removeSubrange(at...)
      case 2:
        guard let field = original.fields.randomElement(using: &self), field < bytes.count else { break }
        bytes[field] = bytes[field] & 0xE0 | UInt8.random(in: 0 ..< 32, using: &self)
      case 3: bytes.insert(contentsOf: (0 ..< length).map { _ in UInt8.random(in: 0 ... 255, using: &self) }, at: at)
      case 4: bytes += other
      default: bytes.replaceSubrange(at..., with: other.dropFirst(at))
      }
    }
    return bytes.map { $0 }  // a copy with no spare capacity: the address sanitizer reports a read past its end
  }
}

/// A sum over the results of a fuzz test (FNV-1a), to compare two runs. It does not depend on the order of the results.
struct Digest: CustomStringConvertible {
  private var sum: UInt64 = 0

  mutating func add(_ bytes: [UInt8]) {
    sum &+= bytes.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01B3 }
  }

  var description: String { String(sum, radix: 16) }
}

/// The random numbers of the cores while a fuzz test runs, or nil for the system's.
@MainActor var coreNumbers: Generator?

/// The random source of the C core in this test bundle. The core calls `arc4random` for the ids that it makes and for
/// the index that a host counts from. The linker resolves that call to this function, not to the system's.
@_cdecl("arc4random") func randomNumberForCore() -> UInt32 {
  MainActor.assumeIsolated {
    guard coreNumbers != nil else { return .random(in: 0 ... .max) }
    return UInt32(truncatingIfNeeded: coreNumbers!.next())
  }
}
