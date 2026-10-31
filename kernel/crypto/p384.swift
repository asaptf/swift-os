// SPDX-License-Identifier: Apache-2.0
// P-384 verification only, adapting p256.swift Montgomery/Jacobian arithmetic
// to twelve 32-bit limbs. Curve constants: SEC 2 v2 section 2.5.1.
// Public points are range-checked and checked against the curve equation.

private typealias Big = InlineArray<12, UInt32>
private let P_MOD: Big = [0xFFFFFFFF, 0x00000000, 0x00000000, 0xFFFFFFFF, 0xFFFFFFFE, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF]
private let N_MOD: Big = [0xCCC52973, 0xECEC196A, 0x48B0A77A, 0x581A0DB2, 0xF4372DDF, 0xC7634D81, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF]
private let G_X: Big = [0x72760AB7, 0x3A545E38, 0xBF55296C, 0x5502F25D, 0x82542A38, 0x59F741E0, 0x8BA79B98, 0x6E1D3B62, 0xF320AD74, 0x8EB1C71E, 0xBE8B0537, 0xAA87CA22]
private let G_Y: Big = [0x90EA0E5F, 0x7A431D7C, 0x1D7E819D, 0x0A60B1CE, 0xB5F0B8C0, 0xE9DA3113, 0x289A147C, 0xF8F41DBD, 0x9292DC29, 0x5D9E98BF, 0x96262C6F, 0x3617DE4A]
private let B_MOD: Big = [0xD3EC2AEF, 0x2A85C8ED, 0x8A2ED19D, 0xC656398D, 0x5013875A, 0x0314088F, 0xFE814112, 0x181D9C6E, 0xE3F82D19, 0x988E056B, 0xE23EE7E4, 0xB3312FA7]


@inline(__always) private func bigZero() -> Big { Big(repeating: 0) }
@inline(__always) private func bigOne() -> Big { [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] }

@inline(__always) private func isZeroBig(_ a: Big) -> Bool {
    var r: UInt32 = 0
    for i in 0..<12 { r |= a[i] }
    return r == 0
}

/// Returns -1, 0, 1 for a < b, a == b, a > b (unsigned).
private func cmpBig(_ a: Big, _ b: Big) -> Int {
    var i = 11
    while i >= 0 {
        if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
        i -= 1
    }
    return 0
}

/// out = a + b; returns the carry out of bit 383.
@discardableResult
private func addBig(_ a: Big, _ b: Big, _ out: inout Big) -> UInt32 {
    var carry: UInt64 = 0
    for i in 0..<12 {
        let s = UInt64(a[i]) + UInt64(b[i]) + carry
        out[i] = UInt32(truncatingIfNeeded: s)
        carry = s >> 32
    }
    return UInt32(carry)
}

/// out = a - b; returns the borrow out of bit 383 (1 if a < b).
@discardableResult
private func subBig(_ a: Big, _ b: Big, _ out: inout Big) -> UInt32 {
    var borrow: UInt64 = 0
    for i in 0..<12 {
        let d = UInt64(a[i]) &- UInt64(b[i]) &- borrow
        out[i] = UInt32(truncatingIfNeeded: d)
        borrow = (d >> 63) & 1   // set when the subtraction underflowed
    }
    return UInt32(borrow)
}

/// (a + b) mod m, valid when a, b < m (so a + b < 2m).
private func addMod(_ a: Big, _ b: Big, _ m: Big) -> Big {
    var s = bigZero()
    let c = addBig(a, b, &s)
    if c != 0 || cmpBig(s, m) >= 0 {
        var t = bigZero()
        subBig(s, m, &t)
        return t
    }
    return s
}

/// (a - b) mod m, valid when a, b < m.
private func subMod(_ a: Big, _ b: Big, _ m: Big) -> Big {
    var d = bigZero()
    let bor = subBig(a, b, &d)
    if bor != 0 {
        var t = bigZero()
        addBig(d, m, &t)
        return t
    }
    return d
}

/// a mod m for a < 2m (single conditional subtraction). Both p and n exceed
/// 2^383, so any 384-bit input is < 2m and one subtraction suffices.
private func reduceOnce(_ a: Big, _ m: Big) -> Big {
    if cmpBig(a, m) >= 0 {
        var t = bigZero()
        subBig(a, m, &t)
        return t
    }
    return a
}

// MARK: - Montgomery context

private struct Mont {
    var m: Big        // modulus
    var n0: UInt32    // -m^{-1} mod 2^32
    var r2: Big       // 2^768 mod m
    var one: Big      // R mod m (= 1 in Montgomery form)
}

/// Inverse of an odd 32-bit value mod 2^32 (Newton's iteration; 5 rounds cover
/// all 32 bits starting from the seed x ≡ x^{-1} mod 12).
private func inv32(_ x: UInt32) -> UInt32 {
    var y = x
    for _ in 0..<5 { y = y &* (2 &- x &* y) }
    return y
}

private func makeMont(_ m: Big) -> Mont {
    let n0 = 0 &- inv32(m[0])              // -(m^{-1}) mod 2^32
    var acc = bigOne()                     // compute 2^768 mod m by doubling 1
    for _ in 0..<768 { acc = addMod(acc, acc, m) }
    var ctx = Mont(m: m, n0: n0, r2: acc, one: bigZero())
    ctx.one = montMul(bigOne(), acc, ctx)  // 1 -> Montgomery form (= R mod m)
    return ctx
}

/// Montgomery multiplication, Separated Operand Scanning (SOS):
/// returns a * b * R^{-1} mod m.
private func montMul(_ a: Big, _ b: Big, _ ctx: Mont) -> Big {
    var t = InlineArray<25, UInt32>(repeating: 0)   // 24 product limbs + carry
    let m = ctx.m

    // t = a * b (schoolbook).
    for i in 0..<12 {
        var carry: UInt64 = 0
        for j in 0..<12 {
            let p = UInt64(a[i]) * UInt64(b[j]) + UInt64(t[i + j]) + carry
            t[i + j] = UInt32(truncatingIfNeeded: p)
            carry = p >> 32
        }
        t[i + 12] = UInt32(truncatingIfNeeded: UInt64(t[i + 12]) + carry)
    }

    // Montgomery reduction.
    for i in 0..<12 {
        let mi = t[i] &* ctx.n0                       // (t[i] * n0) mod 2^32
        var carry: UInt64 = 0
        for j in 0..<12 {
            let p = UInt64(mi) * UInt64(m[j]) + UInt64(t[i + j]) + carry
            t[i + j] = UInt32(truncatingIfNeeded: p)
            carry = p >> 32
        }
        var k = i + 12
        while carry != 0 {
            let p = UInt64(t[k]) + carry
            t[k] = UInt32(truncatingIfNeeded: p)
            carry = p >> 32
            k += 1
        }
    }

    // result = t[12..24]; subtract m once if a final carry occurred or t >= m.
    var res = bigZero()
    for i in 0..<12 { res[i] = t[i + 12] }
    if t[24] != 0 || cmpBig(res, m) >= 0 {
        var u = bigZero()
        subBig(res, m, &u)
        return u
    }
    return res
}

@inline(__always) private func toMont(_ a: Big, _ ctx: Mont) -> Big { montMul(a, ctx.r2, ctx) }
@inline(__always) private func fromMont(_ a: Big, _ ctx: Mont) -> Big { montMul(a, bigOne(), ctx) }

/// Montgomery exponentiation: base (already in Montgomery form) ^ exp, returned
/// in Montgomery form. Square-and-multiply, MSB first.
private func montExp(_ base: Big, _ exp: Big, _ ctx: Mont) -> Big {
    var result = ctx.one
    var bit = 383
    while bit >= 0 {
        result = montMul(result, result, ctx)
        if (exp[bit >> 5] >> UInt32(bit & 31)) & 1 == 1 {
            result = montMul(result, base, ctx)
        }
        bit -= 1
    }
    return result
}

/// Modular inverse of a (plain integer, 0 < a < m) via Fermat: a^(m-2) mod m.
private func modInverse(_ a: Big, _ ctx: Mont) -> Big {
    var two = bigZero(); two[0] = 2
    var expo = bigZero()
    subBig(ctx.m, two, &expo)               // m - 2
    let am = toMont(a, ctx)
    return fromMont(montExp(am, expo, ctx), ctx)
}

/// (a * b) mod m for plain integers a, b < m.
@inline(__always) private func mulMod(_ a: Big, _ b: Big, _ ctx: Mont) -> Big {
    fromMont(montMul(toMont(a, ctx), toMont(b, ctx), ctx), ctx)
}

// MARK: - byte <-> Big (48-byte big-endian, ACME/JOSE wire order)

private func loadBE(_ p: UnsafeRawPointer) -> Big {
    let b = p.assumingMemoryBound(to: UInt8.self)
    var out = bigZero()
    for limb in 0..<12 {
        let base = (11 - limb) * 4   // limb 0 holds the last 4 bytes
        out[limb] = (UInt32(b[base]) << 24) | (UInt32(b[base + 1]) << 16)
                  | (UInt32(b[base + 2]) << 8) | UInt32(b[base + 3])
    }
    return out
}

// MARK: - point arithmetic (Jacobian, coordinates in Montgomery form mod p)

private struct Jac { var x: Big; var y: Big; var z: Big }   // z == 0 ⇒ infinity

private func pointDouble(_ pt: Jac, _ fp: Mont) -> Jac {
    if isZeroBig(pt.z) || isZeroBig(pt.y) {
        return Jac(x: fp.one, y: fp.one, z: bigZero())
    }
    func fmul(_ a: Big, _ b: Big) -> Big { montMul(a, b, fp) }
    func fsqr(_ a: Big) -> Big { montMul(a, a, fp) }
    func fadd(_ a: Big, _ b: Big) -> Big { addMod(a, b, fp.m) }
    func fsub(_ a: Big, _ b: Big) -> Big { subMod(a, b, fp.m) }

    let yy = fsqr(pt.y)
    let xyy = fmul(pt.x, yy)
    let s = fadd(fadd(xyy, xyy), fadd(xyy, xyy))      // 4*X*Y^2
    let zz = fsqr(pt.z)
    let zzzz = fsqr(zz)
    // a = -3: M = 3*(X^2) - 3*(Z^4) = 3*(X - Z^2)*(X + Z^2)
    let xsq3 = { () -> Big in let t = fsqr(pt.x); return fadd(fadd(t, t), t) }()
    let aTerm = { () -> Big in let t = fadd(fadd(zzzz, zzzz), zzzz); return t }()  // 3*Z^4
    let m = fsub(xsq3, aTerm)
    let twoS = fadd(s, s)
    let x3 = fsub(fsqr(m), twoS)
    let yyyy = fsqr(yy)
    let eightYYYY = { () -> Big in
        let a2 = fadd(yyyy, yyyy); let a4 = fadd(a2, a2); return fadd(a4, a4)
    }()
    let y3 = fsub(fmul(m, fsub(s, x3)), eightYYYY)
    let z3 = fmul(fadd(pt.y, pt.y), pt.z)             // 2*Y*Z
    return Jac(x: x3, y: y3, z: z3)
}

private func pointAdd(_ p1: Jac, _ p2: Jac, _ fp: Mont) -> Jac {
    if isZeroBig(p1.z) { return p2 }
    if isZeroBig(p2.z) { return p1 }
    func fmul(_ a: Big, _ b: Big) -> Big { montMul(a, b, fp) }
    func fsqr(_ a: Big) -> Big { montMul(a, a, fp) }
    func fadd(_ a: Big, _ b: Big) -> Big { addMod(a, b, fp.m) }
    func fsub(_ a: Big, _ b: Big) -> Big { subMod(a, b, fp.m) }

    let z1z1 = fsqr(p1.z)
    let z2z2 = fsqr(p2.z)
    let u1 = fmul(p1.x, z2z2)
    let u2 = fmul(p2.x, z1z1)
    let s1 = fmul(p1.y, fmul(p2.z, z2z2))
    let s2 = fmul(p2.y, fmul(p1.z, z1z1))
    if cmpBig(u1, u2) == 0 {
        if cmpBig(s1, s2) == 0 { return pointDouble(p1, fp) }
        return Jac(x: fp.one, y: fp.one, z: bigZero())   // P + (-P) = infinity
    }
    let h = fsub(u2, u1)
    let r = fsub(s2, s1)
    let hh = fsqr(h)
    let hhh = fmul(h, hh)
    let u1hh = fmul(u1, hh)
    let x3 = fsub(fsub(fsqr(r), hhh), fadd(u1hh, u1hh))
    let y3 = fsub(fmul(r, fsub(u1hh, x3)), fmul(s1, hhh))
    let z3 = fmul(fmul(p1.z, p2.z), h)
    return Jac(x: x3, y: y3, z: z3)
}

/// k * P (k a plain integer), double-and-add, MSB first.
private func scalarMult(_ k: Big, _ pt: Jac, _ fp: Mont) -> Jac {
    var r = Jac(x: fp.one, y: fp.one, z: bigZero())   // infinity
    var bit = 383
    while bit >= 0 {
        r = pointDouble(r, fp)
        if (k[bit >> 5] >> UInt32(bit & 31)) & 1 == 1 {
            r = pointAdd(r, pt, fp)
        }
        bit -= 1
    }
    return r
}

/// Base point G as a Jacobian point in Montgomery form.
private func baseG(_ fp: Mont) -> Jac {
    Jac(x: toMont(G_X, fp), y: toMont(G_Y, fp), z: fp.one)
}

/// Affine coordinates (plain integer form) of a non-infinity Jacobian point.
private func toAffine(_ pt: Jac, _ fp: Mont) -> (x: Big, y: Big) {
    let zinv = montExp(pt.z, { () -> Big in
        var two = bigZero(); two[0] = 2
        var e = bigZero(); subBig(fp.m, two, &e); return e
    }(), fp)                                  // Z^{-1} in Montgomery form
    let zinv2 = montMul(zinv, zinv, fp)
    let zinv3 = montMul(zinv2, zinv, fp)
    let x = fromMont(montMul(pt.x, zinv2, fp), fp)
    let y = fromMont(montMul(pt.y, zinv3, fp), fp)
    return (x, y)
}


// ECDSA verification with a 48-byte digest and r/s magnitudes.
func p384Verify(_ pubX48: UnsafeRawPointer, _ pubY48: UnsafeRawPointer,
                _ hash48: UnsafeRawPointer,
                _ r48: UnsafeRawPointer, _ s48: UnsafeRawPointer) -> Bool {
    let fp = makeMont(P_MOD)
    let fn = makeMont(N_MOD)
    let r = loadBE(r48)
    let s = loadBE(s48)
    if isZeroBig(r) || cmpBig(r, N_MOD) >= 0 { return false }
    if isZeroBig(s) || cmpBig(s, N_MOD) >= 0 { return false }
    let z = reduceOnce(loadBE(hash48), N_MOD)
    let w = modInverse(s, fn)
    let u1 = mulMod(z, w, fn)
    let u2 = mulMod(r, w, fn)
    let x = loadBE(pubX48), y = loadBE(pubY48)
    if cmpBig(x, P_MOD) >= 0 || cmpBig(y, P_MOD) >= 0 { return false }
    let xm = toMont(x, fp), ym = toMont(y, fp)
    let lhs = montMul(ym, ym, fp)
    let x3 = montMul(montMul(xm, xm, fp), xm, fp)
    let threeX = addMod(addMod(xm, xm, P_MOD), xm, P_MOD)
    let rhs = addMod(subMod(x3, threeX, P_MOD), toMont(B_MOD, fp), P_MOD)
    if cmpBig(lhs, rhs) != 0 { return false }
    let q = Jac(x: xm, y: ym, z: fp.one)
    let r1 = scalarMult(u1, baseG(fp), fp)
    let r2 = scalarMult(u2, q, fp)
    let sum = pointAdd(r1, r2, fp)
    if isZeroBig(sum.z) { return false }
    let aff = toAffine(sum, fp)
    let v = reduceOnce(aff.x, N_MOD)
    return cmpBig(v, r) == 0
}
