// SPDX-License-Identifier: Apache-2.0
// Production renewal runs serially under crond. Candidate issuance never touches
// the live pair. swupdate seed recovers the two-rename transaction before nginx.
private func renewPath(_ s: String) -> [UInt8] { Array(s.utf8) }

private func renewRun(_ args: [String]) -> Int32 {
    var pointers = args.map { arg -> UnsafeMutablePointer<CChar>? in
        let bytes = Array(arg.utf8) + [0]
        let p = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count)
        for i in bytes.indices { p[i] = CChar(bitPattern: bytes[i]) }
        return p
    }
    defer { for p in pointers { p?.deallocate() } }
    pointers.append(nil)
    return pointers.withUnsafeMutableBufferPointer { av in
        Int32(swiftos_run(av[0]!, av.baseAddress!))
    }
}

private func renewSync() -> Bool {
    let fd = withCPath(acmeBytes("/data/tls")) { swiftos_open($0, 0) }
    if fd < 0 { return false }
    let ok = swiftos_fsync(fd) == 0
    _ = swiftos_close(fd)
    return ok
}

private func renewRename(_ from: String, _ to: String) -> Bool {
    withCPath(renewPath(from)) { f in withCPath(renewPath(to)) { swiftos_rename(f, $0) == 0 } }
}

private func renewRemovePair(_ dir: String) {
    for name in ["server.crt", "server.key"] {
        _ = withCPath(renewPath(dir + "/" + name)) { swiftos_unlink($0) }
    }
    _ = withCPath(renewPath(dir)) { swiftos_rmdir($0) }
}

private func renewLock() -> Bool {
    let path = acmeBytes("/data/acme/renew-lock")
    if withCPath(path, { swiftos_mkdir($0) }) == 0 { return true }
    var mode: UInt32 = 0, uid: UInt32 = 0, gid: UInt32 = 0, links: UInt32 = 0
    var size: UInt = 0, modified: UInt = 0
    let rc = withCPath(path) { swiftos_stat($0, &mode, &uid, &gid, &links, &size, &modified) }
    let now = UInt(swiftos_time())
    // crond serializes scheduled jobs. Reclaim an abandoned lease on a later
    // check so a killed/OOM-aborted client cannot block all future renewals.
    if rc != 0 || !certificateRenewalLeaseExpired(modified: UInt64(modified), now: UInt64(now)) { return false }
    if withCPath(path, { swiftos_rmdir($0) }) != 0 { return false }
    return withCPath(path, { swiftos_mkdir($0) }) == 0
}

func renewProduction(force: Bool = false) -> Int32 {
    guard let config = readFile(acmeBytes("/etc/swos/acme-domain"), 256) else {
        emitLine("acme: renewal disabled (no domain configured)"); return 0
    }
    let domainBytes = config.filter { $0 != 10 && $0 != 13 }
    if domainBytes.isEmpty || domainBytes.count > 253 || !domainBytes.allSatisfy({
        ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 46
    }) { emitLine("acme: FAIL invalid renewal domain"); return 1 }
    let domain = String(decoding: domainBytes, as: UTF8.self)
    mkdirC(acmeBytes("/data/acme"))
    if withCPath(acmeBytes("/data/acme"), { swiftos_chmod($0, 0o700) }) != 0 { return 1 }
    // A bounded lease protects ordinary overlap; scheduled jobs are serialized.
    if !renewLock() {
        emitLine("acme: renewal already running"); return 1
    }
    defer { _ = withCPath(acmeBytes("/data/acme/renew-lock")) { swiftos_rmdir($0) } }
    mkdirC(acmeBytes("/data/acme"))
    var outcome = acmeBytes("failed")
    defer {
        var record = acmeBytes("checked=") + decimal(UInt(swiftos_time()))
        record += acmeBytes("\nresult=") + outcome + acmeBytes("\n")
        _ = writeFile(acmeBytes("/data/acme/renewal-status"), record)
    }
    let nginx = ["/sbin/nginx", "-c", "/usr/etc/nginx/nginx-prod.conf"]
    let marker = acmeBytes("/data/tls/reload-pending")
    if fileExists(marker) {
        if renewRun(nginx + ["-t"]) != 0 || renewRun(nginx + ["-s", "reload"]) != 0 {
            emitLine("acme: FAIL retry nginx reload"); return 1
        }
        _ = withCPath(marker) { swiftos_unlink($0) }
        if !renewSync() { return 1 }
    }
    let now = UInt64(swiftos_time())
    guard let pem = readFile(acmeBytes("/data/tls/current/server.crt"), 65536),
          let der = pemReadCertificates(pem).first, let cert = parseX509(der),
          let due = certificateRenewalDue(notBefore: cert.notBefore, notAfter: cert.notAfter, now: now) else {
        emitLine("acme: FAIL certificate or wall clock invalid"); return 1
    }
    if !due && !force {
        outcome = acmeBytes("not-due")
        emitKV("acme: renewal not due; expires UTC=", decimal(UInt(cert.notAfter)))
        return 0
    }
    let attempt = acmeBytes("/data/acme/last-attempt")
    if !force, let bytes = readFile(attempt, 32) {
        var previous: UInt64 = 0
        for c in bytes {
            if c < 48 || c > 57 || previous > (UInt64.max - UInt64(c - 48)) / 10 {
                emitLine("acme: FAIL invalid retry state"); return 1
            }
            previous = previous * 10 + UInt64(c - 48)
        }
        if certificateRenewalRetryDeferred(previous: previous, now: now) {
            outcome = acmeBytes("retry-deferred")
            emitLine("acme: renewal retry deferred"); return 0
        }
    }
    mkdirC(acmeBytes("/data/acme"))
    if !writeFile(attempt, decimal(UInt(now))) { return 1 }
    // The challenge root is independent of atomically swapped website releases.
    mkdirC(acmeBytes("/data/tls/challenges"))
    if renewRun(["/bin/acme", "acme-v02.api.letsencrypt.org", "443", "/directory",
                 domain, "/data/tls/challenges", "/data/acme", "--force"]) != 0 {
        emitLine("acme: FAIL renewal issuance; live pair retained"); return 1
    }
    let source = "/data/acme/" + domain
    guard let chain = readFile(renewPath(source + "/cert.pem"), 65536),
          let key = readFile(renewPath(source + "/key.pem"), 8192) else { return 1 }
    let next = "/data/tls/renew-next", current = "/data/tls/current", previous = "/data/tls/renew-prev"
    renewRemovePair(next)
    mkdirC(renewPath(next))
    if !writeFile(renewPath(next + "/server.key"), key) ||
       withCPath(renewPath(next + "/server.key"), { swiftos_chmod($0, 0o600) }) != 0 ||
       !writeFile(renewPath(next + "/server.crt"), chain) || !renewSync() { return 1 }
    // Durable marker ensures a failed reload is retried even though the new
    // certificate's validity would otherwise make the next check skip renewal.
    if !writeFile(marker, acmeBytes("reload\n")) { return 1 }
    renewRemovePair(previous)
    if !renewSync() || !renewRename(current, previous) || !renewSync() { return 1 }
    if !renewRename(next, current) || !renewSync() {
        _ = renewRename(previous, current); _ = renewSync(); return 1
    }
    if renewRun(nginx + ["-t"]) != 0 {
        // Keep the last working pair if nginx rejects the candidate.
        if renewRename(current, next) { _ = renewRename(previous, current) }
        _ = renewSync()
        emitLine("acme: FAIL nginx validation; previous pair restored"); return 1
    }
    if renewRun(nginx + ["-s", "reload"]) != 0 { return 1 }
    _ = withCPath(marker) { swiftos_unlink($0) }
    if !renewSync() { return 1 }
    outcome = acmeBytes("renewed")
    emitLine("acme: renewed and nginx reload requested")
    return 0
}
