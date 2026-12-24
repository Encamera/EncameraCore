//
//  Poly1305Field.swift
//  EncameraVideoRepair
//

import Foundation

/// An integer modulo 2^130 - 5, the field Poly1305 computes in, held as five
/// 26-bit limbs. Only what solving a tag equation needs; not constant-time, which
/// is acceptable because it runs on the user's own files and answers no one else.
struct Poly1305Field {
    private static let limbMask: UInt64 = (1 << 26) - 1

    private var limbs: (UInt64, UInt64, UInt64, UInt64, UInt64)

    private init(limbs: (UInt64, UInt64, UInt64, UInt64, UInt64)) {
        self.limbs = limbs
    }

    /// `low + high * 2^64 + top * 2^128`, for a `top` below 4.
    init(low: UInt64, high: UInt64 = 0, top: UInt64 = 0) {
        let mask = Self.limbMask
        limbs = (low & mask,
                 (low >> 26) & mask,
                 ((low >> 52) | (high << 12)) & mask,
                 (high >> 14) & mask,
                 (high >> 40) | (top << 24))
    }

    static let zero = Poly1305Field(low: 0)
    static let one = Poly1305Field(low: 1)

    static func + (a: Poly1305Field, b: Poly1305Field) -> Poly1305Field {
        carried((a.limbs.0 + b.limbs.0, a.limbs.1 + b.limbs.1, a.limbs.2 + b.limbs.2,
                 a.limbs.3 + b.limbs.3, a.limbs.4 + b.limbs.4))
    }

    static func - (a: Poly1305Field, b: Poly1305Field) -> Poly1305Field {
        // 4 * (2^130 - 5) is added first so that no limb goes below zero.
        let first: UInt64 = (1 << 28) - 20
        let other: UInt64 = (1 << 28) - 4
        return carried((a.limbs.0 + first - b.limbs.0, a.limbs.1 + other - b.limbs.1, a.limbs.2 + other - b.limbs.2,
                        a.limbs.3 + other - b.limbs.3, a.limbs.4 + other - b.limbs.4))
    }

    static func * (a: Poly1305Field, b: Poly1305Field) -> Poly1305Field {
        let (a0, a1, a2, a3, a4) = a.limbs
        let (b0, b1, b2, b3, b4) = b.limbs
        // 2^130 is 5, so a product that overflows the top limb wraps round times 5.
        let (w1, w2, w3, w4) = (b1 * 5, b2 * 5, b3 * 5, b4 * 5)
        let c0 = a0 * b0 + a1 * w4 + a2 * w3 + a3 * w2 + a4 * w1
        let c1 = a0 * b1 + a1 * b0 + a2 * w4 + a3 * w3 + a4 * w2
        let c2 = a0 * b2 + a1 * b1 + a2 * b0 + a3 * w4 + a4 * w3
        let c3 = a0 * b3 + a1 * b2 + a2 * b1 + a3 * b0 + a4 * w4
        let c4 = a0 * b4 + a1 * b3 + a2 * b2 + a3 * b1 + a4 * b0
        return carried((c0, c1, c2, c3, c4))
    }

    func raised(to exponent: Int) -> Poly1305Field {
        var result = Poly1305Field.one
        var base = self
        var remaining = exponent
        while remaining > 0 {
            if remaining & 1 == 1 { result = result * base }
            base = base * base
            remaining >>= 1
        }
        return result
    }

    /// The multiplicative inverse by Fermat's little theorem, or nil for zero.
    var inverse: Poly1305Field? {
        guard !isZero else { return nil }
        // The exponent is 2^130 - 7, which is binary 1 (127 times) followed by 001.
        var result = Poly1305Field.one
        for bit in stride(from: 129, through: 0, by: -1) {
            result = result * result
            if bit != 1 && bit != 2 { result = result * self }
        }
        return result
    }

    var isZero: Bool {
        let value = canonical
        return value.low == 0 && value.high == 0 && value.top == 0
    }

    /// The value in 0..<2^130 - 5, as `low + high * 2^64 + top * 2^128`.
    var canonical: (low: UInt64, high: UInt64, top: UInt64) {
        let mask = Self.limbMask
        var (l0, l1, l2, l3, l4) = Self.carried(Self.carried(limbs).limbs).limbs
        // Adding 5 overflows 2^130 exactly when the value is at least the modulus.
        var t0 = l0 + 5
        var t1 = l1 + (t0 >> 26); t0 &= mask
        var t2 = l2 + (t1 >> 26); t1 &= mask
        var t3 = l3 + (t2 >> 26); t2 &= mask
        var t4 = l4 + (t3 >> 26); t3 &= mask
        if t4 >> 26 != 0 {
            t4 &= mask
            (l0, l1, l2, l3, l4) = (t0, t1, t2, t3, t4)
        }
        return (l0 | (l1 << 26) | (l2 << 52), (l2 >> 12) | (l3 << 14) | (l4 << 40), l4 >> 24)
    }

    private static func carried(_ c: (UInt64, UInt64, UInt64, UInt64, UInt64)) -> Poly1305Field {
        let mask = limbMask
        var (c0, c1, c2, c3, c4) = c
        c1 += c0 >> 26; c0 &= mask
        c2 += c1 >> 26; c1 &= mask
        c3 += c2 >> 26; c2 &= mask
        c4 += c3 >> 26; c3 &= mask
        c0 += (c4 >> 26) * 5; c4 &= mask
        c1 += c0 >> 26; c0 &= mask
        c2 += c1 >> 26; c1 &= mask
        return Poly1305Field(limbs: (c0, c1, c2, c3, c4))
    }
}
