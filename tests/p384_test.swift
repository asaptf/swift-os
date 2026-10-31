// SPDX-License-Identifier: Apache-2.0
import Foundation

@main struct P384Test {
    static func bytes(_ path: String) -> [UInt8] { Array(try! Data(contentsOf: URL(fileURLWithPath: path))) }
    static func main() {
        let dir = CommandLine.arguments[1]
        for i in 0..<9 {
            let prefix = dir + "/case-" + String(i)
            let publicDER = bytes(prefix + ".pub")
            let point = Array(publicDER.suffix(97))
            let signature = bytes(prefix + ".sig"), message = bytes(prefix + ".msg")
            var digest = [UInt8](repeating: 0, count: 48)
            (message + [0]).withUnsafeBytes { m in digest.withUnsafeMutableBytes { d in
                sha384(m.baseAddress!, message.count, d.baseAddress!)
            } }
            precondition(digest == bytes(prefix + ".hash"), "SHA-384 mismatch")
            precondition(ecdsaP384VerifyDER(point97: point, hash48: digest, derSig: signature), "valid signature rejected")
            digest[0] ^= 1
            precondition(!ecdsaP384VerifyDER(point97: point, hash48: digest, derSig: signature))
            digest[0] ^= 1
            var badSignature = signature; badSignature[badSignature.count - 1] ^= 1
            precondition(!ecdsaP384VerifyDER(point97: point, hash48: digest, derSig: badSignature))
            var badPoint = point; badPoint[20] ^= 1
            precondition(!ecdsaP384VerifyDER(point97: badPoint, hash48: digest, derSig: signature))
            precondition(!ecdsaP384VerifyDER(point97: [4] + [UInt8](repeating: 255, count: 96), hash48: digest, derSig: signature))
            precondition(!ecdsaP384VerifyDER(point97: [4] + [UInt8](repeating: 0, count: 96), hash48: digest, derSig: signature))
            precondition(!ecdsaP384VerifyDER(point97: point, hash48: digest, derSig: signature + [0]))
        }
        let chain = pemReadCertificates(bytes(dir + "/live-chain.pem")).compactMap { parseX509($0) }
        let roots = pemReadCertificates(bytes(CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "build/base-root/etc/ssl/cert.pem")).compactMap { parseX509($0) }
        precondition(!chain.isEmpty)
        precondition(x509VerifyChain(leaf: chain[0], intermediates: Array(chain.dropFirst()), roots: roots,
                              hostname: "acme-v02.api.letsencrypt.org",
                              now: unixToYYYYMMDDHHMMSS(UInt64(Date().timeIntervalSince1970))))
        precondition(!x509VerifyChain(leaf: chain[0], intermediates: Array(chain.dropFirst()), roots: roots,
                               hostname: "invalid.example", now: unixToYYYYMMDDHHMMSS(UInt64(Date().timeIntervalSince1970))))
        print("PASS: SHA-384/OpenSSL boundary vectors, P-384 signatures, malformed inputs and certificate chain")
    }
}
