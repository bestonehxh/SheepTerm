// The two modular operations a password proof (SRP, in SheepRemote) needs on top of `MontgomeryContext.pow`.
// Same promise as there: for operands already below the modulus, neither the branches nor the memory accesses depend on
// their value. A larger operand is reduced first, variable-time, so it has to be public.

extension MontgomeryContext {
    /// a·b mod n.
    public func multiply(_ a: BigUInt, _ b: BigUInt) -> BigUInt { BigUInt(limbs: mul(toMontgomery(a), reducedLimbs(b))) }

    /// a − b mod n.
    public func subtract(_ a: BigUInt, _ b: BigUInt) -> BigUInt {
        let x = reducedLimbs(a), y = reducedLimbs(b)
        var out = [UInt64](repeating: 0, count: k), borrow: UInt64 = 0, carry: UInt64 = 0
        for i in 0..<k {
            let (d1, b1) = x[i].subtractingReportingOverflow(y[i]), (d2, b2) = d1.subtractingReportingOverflow(borrow)
            out[i] = d2; borrow = (b1 ? 1 : 0) | (b2 ? 1 : 0)
        }
        let mask = 0 &- borrow                                   // went below zero: add n back, else add nothing
        for i in 0..<k {
            let (s1, c1) = out[i].addingReportingOverflow(n[i] & mask), (s2, c2) = s1.addingReportingOverflow(carry)
            out[i] = s2; carry = (c1 ? 1 : 0) | (c2 ? 1 : 0)
        }
        return BigUInt(limbs: out)
    }

    private func reducedLimbs(_ x: BigUInt) -> [UInt64] { Self.padded((x < modulus ? x : x % modulus).limbs, k) }
}
