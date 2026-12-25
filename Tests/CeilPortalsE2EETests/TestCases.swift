// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import Foundation

/// Reads a file of the shared test cases, `vectors.json` or `sessions.json`, from the folder named by the environment
/// variable `E2EE_VECTORS`, or else from the folder `e2ee-vectors` next to this repository.
func testCases<Cases: Decodable>(_ file: String) throws -> Cases {
  let sibling = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("e2ee-vectors")
  let folder = ProcessInfo.processInfo.environment["E2EE_VECTORS"].map { URL(fileURLWithPath: $0) } ?? sibling
  let path = folder.appendingPathComponent(file)
  guard let text = try? Data(contentsOf: path) else {
    throw Unreadable(
      description: "cannot read the test cases from \(path.path): set E2EE_VECTORS to the folder that contains \(file)")
  }
  return try JSONDecoder().decode(Cases.self, from: text)
}

private struct Unreadable: Error, CustomStringConvertible {
  let description: String
}

/// Bytes that the test cases state in hex.
@propertyWrapper struct Hex: Decodable {
  let wrappedValue: [UInt8]

  init(from decoder: any Decoder) throws {
    wrappedValue = bytes(hex: try decoder.singleValueContainer().decode(String.self))
  }
}

/// Converts hex digits to bytes, two digits per byte.
func bytes(hex digits: String) -> [UInt8] {
  let digits = Array(digits.utf8)
  return stride(from: 0, to: digits.count, by: 2).map {
    UInt8(String(decoding: digits[$0 ..< $0 + 2], as: UTF8.self), radix: 16)!
  }
}

/// The values of `vectors.json`.
struct Vectors: Decodable {
  struct Side: Decodable {
    let address: String, staticPublicInLink: String
    @Hex var staticPrivate: [UInt8]
    @Hex var staticPublic: [UInt8]
    @Hex var ephemeralPrivate: [UInt8]
    @Hex var ephemeralPublic: [UInt8]
  }

  struct Keys: Decodable {
    @Hex var initiatorToResponder: [UInt8]
    @Hex var responderToInitiator: [UInt8]
  }

  struct DataMessage: Decodable {
    let from: String, counter: UInt64
    @Hex var frame: [UInt8]
    @Hex var message: [UInt8]
  }

  /// An initiation or a response, and the one check that refuses it. An entry without `check` is refused by several.
  struct RefusedHandshakeMessage: Decodable {
    let why: String, check: String?
    @Hex var message: [UInt8]
  }

  struct AcceptedInitiation: Decodable {
    let note: String
    @Hex var message: [UInt8]
    @Hex var initiatorStatic: [UInt8]
  }

  struct AcceptedResponse: Decodable {
    let note: String
    @Hex var message: [UInt8]
  }

  struct RefusedKeyText: Decodable {
    let text: String, why: String
  }

  struct AcceptedKeyText: Decodable {
    let text: String, note: String
    @Hex var key: [UInt8]
  }

  /// A data message. One with the check `authentication` cannot be decrypted. One without `check` is dropped without
  /// being decrypted.
  struct RefusedData: Decodable {
    let from: String, why: String, check: String?
    @Hex var message: [UInt8]
  }

  struct Memory: Decodable {
    struct Sequence: Decodable {
      let note: String, steps: [Step]
    }

    struct Step: Decodable {
      let counter: UInt64, result: String
      @Hex var message: [UInt8]
    }

    let sequences: [Sequence]
    @Hex var key: [UInt8]
    @Hex var frame: [UInt8]
  }

  let name: String, link: String
  let initiator: Side, responder: Side, keys: Keys
  let data: [DataMessage], refusedData: [RefusedData], memory: Memory
  let refusedInitiations: [RefusedHandshakeMessage], acceptedInitiations: [AcceptedInitiation]
  let refusedResponses: [RefusedHandshakeMessage], acceptedResponses: [AcceptedResponse]
  let refusedKeyTexts: [RefusedKeyText], acceptedKeyTexts: [AcceptedKeyText]
  @Hex var prologue: [UInt8]
  @Hex var initiation: [UInt8]
  @Hex var response: [UInt8]
  @Hex var handshakeHash: [UInt8]
}
