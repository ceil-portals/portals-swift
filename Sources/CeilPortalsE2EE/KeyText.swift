// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

import CryptoKit
import Foundation

/// A public key as text, for a link: its 32 bytes in base64url without padding, which is 43 characters. Every key has
/// exactly one text, so two texts are the same key only if they are equal.
public enum KeyText {
  /// Returns the text of a public key.
  public static func write(_ key: Curve25519.KeyAgreement.PublicKey) -> String {
    key.rawRepresentation.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  /// Reads the text of a public key.
  ///
  /// - Returns: The key, or nil if the text is not the one text of a canonical key.
  public static func read(_ text: String) -> Curve25519.KeyAgreement.PublicKey? {
    let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
    // The decoder ignores some differences, such as the unused bits of the last character. The comparison does not.
    guard let bytes = Data(base64Encoded: base64), let key = try? PublicKey(rawRepresentation: bytes), key.isCanonical,
      write(key) == text
    else { return nil }
    return key
  }
}

extension Curve25519.KeyAgreement.PublicKey {
  /// Whether the key is canonical: its bytes, read as a little-endian number, are below 2^255 - 19. X25519 reads any
  /// other bytes as a second form of a canonical key, and CryptoKit does not reject them. Only canonical keys are
  /// accepted here, so that one side cannot appear as two.
  var isCanonical: Bool {
    rawRepresentation.reversed().lexicographicallyPrecedes([0x7F] + [UInt8](repeating: 0xFF, count: 30) + [0xED])
  }
}
