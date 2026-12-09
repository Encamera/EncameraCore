//
//  FourCharacterString.swift
//  EncameraCore
//

import Foundation

/// Spells a `FourCharCode`, such as a pixel format or codec type, as its four
/// ASCII characters: `420v` for 8-bit 4:2:0 video, `hvc1` for HEVC.
///
/// A `FourCharCode` packs one character per byte, first character in the most
/// significant byte, so the bytes are read from the top down. Falls back to the
/// decimal value when a byte isn't ASCII.
func fourCharacterString(from code: FourCharCode) -> String {
    let bitShiftsFromFirstToLastCharacter: [FourCharCode] = [24, 16, 8, 0]
    let characterBytes = bitShiftsFromFirstToLastCharacter.map { shift in
        UInt8((code >> shift) & 0xFF)
    }
    return String(bytes: characterBytes, encoding: .ascii) ?? String(code)
}
