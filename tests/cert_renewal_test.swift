// SPDX-License-Identifier: Apache-2.0
@main struct RenewalTest {
    static func main() {
        func time(_ date: UInt64) -> UInt64 { certificateUnixTime(date)! }
        precondition(time(19700101000000) == 0)
        precondition(time(20000101000000) == 946684800)
        precondition(certificateUnixTime(21000229000000) == nil)
        precondition(time(20240301000000) - time(20240228000000) == 172800)
        let start: UInt64 = 20260101000000, end: UInt64 = 20260401000000
        precondition(certificateRenewalDue(notBefore: start, notAfter: end, now: time(20260301000000)) == false)
        precondition(certificateRenewalDue(notBefore: start, notAfter: end, now: time(20260302000000)) == true)
        precondition(certificateRenewalDue(notBefore: start, notAfter: end, now: time(end)) == true)
        precondition(certificateRenewalDue(notBefore: start, notAfter: end, now: time(start) - 1) == nil)
        precondition(certificateRenewalDue(notBefore: end, notAfter: start, now: time(end)) == nil)
        // A six-day certificate must renew after three days, not thirty days early.
        precondition(certificateRenewalDue(notBefore: start, notAfter: 20260107000000, now: time(20260103000000)) == false)
        precondition(certificateRenewalDue(notBefore: start, notAfter: 20260107000000, now: time(20260104000000)) == true)
        precondition(!certificateRenewalLeaseExpired(modified: 100, now: 21699))
        precondition(certificateRenewalLeaseExpired(modified: 100, now: 21700))
        precondition(certificateRenewalLeaseExpired(modified: 0, now: 100))
        precondition(certificateRenewalLeaseExpired(modified: 200, now: 100))
        precondition(certificateRenewalRetryDeferred(previous: 100, now: 100))
        precondition(!certificateRenewalRetryDeferred(previous: 200, now: 100))
        precondition(!certificateRenewalRetryDeferred(previous: 100, now: 43300))
        print("PASS: renewal window, short lifetimes, expiry, invalid clock and leap dates")
    }
}
