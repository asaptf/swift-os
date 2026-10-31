// SPDX-License-Identifier: Apache-2.0
// Shared renewal policy, independent of wall-clock and filesystem APIs.
func certificateUnixTime(_ stamp: UInt64) -> UInt64? {
    let year = Int(stamp / 10000000000)
    let month = Int(stamp / 100000000 % 100)
    let day = Int(stamp / 1000000 % 100)
    let hour = stamp / 10000 % 100, minute = stamp / 100 % 100, second = stamp % 100
    if year < 1970 || year > 9999 || month < 1 || month > 12 || day < 1 || hour > 23 || minute > 59 || second > 59 { return nil }
    func leap(_ y: Int) -> Bool { y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) }
    let lengths = [31, leap(year) ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
    if day > lengths[month - 1] { return nil }
    var days = 0
    for y in 1970..<year { days += leap(y) ? 366 : 365 }
    for m in 0..<(month - 1) { days += lengths[m] }
    days += day - 1
    return UInt64(days) * 86400 + hour * 3600 + minute * 60 + second
}

func certificateRenewalDue(notBefore: UInt64, notAfter: UInt64, now: UInt64) -> Bool? {
    guard let start = certificateUnixTime(notBefore), let end = certificateUnixTime(notAfter),
          end > start, now >= start else { return nil }
    if now >= end { return true }
    // Short-lived certificates renew halfway through their lifetime.
    let lifetime = end - start
    return end - now <= lifetime / (lifetime < 10 * 86400 ? 2 : 3)
}

// Reclaim abandoned leases and tolerate wall-clock correction after a crash.
func certificateRenewalLeaseExpired(modified: UInt64, now: UInt64) -> Bool {
    modified == 0 || modified > now || now - modified >= 21600
}

func certificateRenewalRetryDeferred(previous: UInt64, now: UInt64) -> Bool {
    previous <= now && now - previous < 43200
}
