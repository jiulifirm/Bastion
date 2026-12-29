import Foundation
import Testing
@testable import BastionCore

@Test("RFC 6238 Appendix B vectors for all supported hashes")
func totpRFCVectors() throws {
    let seeds = [
        "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ",
        "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZA",
        "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQGEZDGNA",
    ]
    let algorithms = ["SHA1", "SHA256", "SHA512"]
    let times: [TimeInterval] = [59, 1_111_111_109, 1_111_111_111, 1_234_567_890, 2_000_000_000, 20_000_000_000]
    let expected = [
        ["94287082", "07081804", "14050471", "89005924", "69279037", "65353130"],
        ["46119246", "68084774", "67062674", "91819424", "90698825", "77737706"],
        ["90693936", "25091201", "99943326", "93441116", "38618901", "47863826"],
    ]
    for algorithm in 0..<3 {
        let token = try TOTP("otpauth://totp/test?secret=\(seeds[algorithm])&algorithm=\(algorithms[algorithm])&digits=8")
        for time in times.indices {
            #expect(try token.code(at: Date(timeIntervalSince1970: times[time])) == expected[algorithm][time])
        }
    }
}

@Test("TOTP rejects ambiguous or invalid configuration and handles the expiry boundary")
func totpValidation() throws {
    let seed = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
    for input in ["short", seed + "!", "otpauth://hotp/test?secret=\(seed)",
                  "otpauth://totp/test?secret=\(seed)&secret=\(seed)",
                  "otpauth://totp/test?secret=\(seed)&digits=5",
                  "otpauth://totp/test?secret=\(seed)&period=0",
                  "otpauth://totp/test?secret=\(seed)&algorithm=MD5"] {
        #expect(throws: TOTPError.self) { try TOTP(input) }
    }
    let token = try TOTP(seed)
    #expect(try token.code(at: Date(timeIntervalSince1970: 59)) == "287082")
    #expect(token.secondsRemaining(at: Date(timeIntervalSince1970: 59)) == 1)
    #expect(token.secondsRemaining(at: Date(timeIntervalSince1970: 60)) == 30)
    #expect(throws: TOTPError.self) { try token.code(at: Date(timeIntervalSince1970: -1)) }
}
