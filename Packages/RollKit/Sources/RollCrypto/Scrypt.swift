import CommonCrypto
import Foundation

/// scrypt (RFC 7914): PBKDF2-HMAC-SHA-256 from CommonCrypto around scryptROMix with a Salsa20/8 core.
enum Scrypt {
    enum Failure: Error, Equatable {
        case invalidParameters
        case pbkdf2Failed(Int32)
    }

    static func deriveKey(password: [UInt8], salt: [UInt8], n: Int, r: Int, p: Int, length: Int) throws -> [UInt8] {
        // N must be a power of two greater than 1; r * p < 2^30; 128 * r * N must fit in memory arithmetic.
        guard n > 1, n & (n - 1) == 0, n <= Int(UInt32.max),
            r >= 1, p >= 1, r <= (1 << 30) / p - 1,
            length >= 1,
            n <= Int.max / (128 * r)
        else { throw Failure.invalidParameters }

        let blockBytes = 128 * r
        var b = try pbkdf2SHA256(password: password, salt: salt, rounds: 1, length: p * blockBytes)

        let words = 32 * r
        let x = UnsafeMutablePointer<UInt32>.allocate(capacity: words)
        let y = UnsafeMutablePointer<UInt32>.allocate(capacity: words)
        let v = UnsafeMutablePointer<UInt32>.allocate(capacity: n * words)
        defer {
            x.deallocate()
            y.deallocate()
            v.deallocate()
        }

        b.withUnsafeMutableBytes { bytes in
            for block in 0..<p {
                let base = bytes.baseAddress! + block * blockBytes
                load(base, into: x, words: words)
                roMix(x, v: v, scratch: y, n: n, r: r)
                store(x, into: base, words: words)
            }
        }
        // Scrub the working memory: it holds values derived from the passphrase.
        x.update(repeating: 0, count: words)
        y.update(repeating: 0, count: words)
        v.update(repeating: 0, count: n * words)

        return try pbkdf2SHA256(password: password, salt: b, rounds: 1, length: length)
    }

    static func pbkdf2SHA256(password: [UInt8], salt: [UInt8], rounds: UInt32, length: Int) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: length)
        // CommonCrypto wants non-null pointers even for empty inputs.
        let passwordBuffer = password.isEmpty ? [0] : password
        let saltBuffer = salt.isEmpty ? [0] : salt
        let status = passwordBuffer.withUnsafeBytes { passwordBytes in
            saltBuffer.withUnsafeBytes { saltBytes in
                output.withUnsafeMutableBytes { outputBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.baseAddress!.assumingMemoryBound(to: CChar.self), password.count,
                        saltBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                        outputBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), length)
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.pbkdf2Failed(status) }
        return output
    }

    // MARK: - Test entry points on byte arrays

    static func salsa20_8(_ block: [UInt8]) -> [UInt8] {
        precondition(block.count == 64)
        var bytes = block
        let words = UnsafeMutablePointer<UInt32>.allocate(capacity: 16)
        defer { words.deallocate() }
        bytes.withUnsafeMutableBytes { raw in
            load(raw.baseAddress!, into: words, words: 16)
            salsa20_8(words)
            store(words, into: raw.baseAddress!, words: 16)
        }
        return bytes
    }

    static func roMix(_ block: [UInt8], n: Int, r: Int) -> [UInt8] {
        precondition(block.count == 128 * r)
        var bytes = block
        let words = 32 * r
        let x = UnsafeMutablePointer<UInt32>.allocate(capacity: words)
        let y = UnsafeMutablePointer<UInt32>.allocate(capacity: words)
        let v = UnsafeMutablePointer<UInt32>.allocate(capacity: n * words)
        defer {
            x.deallocate()
            y.deallocate()
            v.deallocate()
        }
        bytes.withUnsafeMutableBytes { raw in
            load(raw.baseAddress!, into: x, words: words)
            roMix(x, v: v, scratch: y, n: n, r: r)
            store(x, into: raw.baseAddress!, words: words)
        }
        return bytes
    }

    // MARK: - Core

    private static func load(_ bytes: UnsafeMutableRawPointer, into words: UnsafeMutablePointer<UInt32>, words count: Int) {
        for index in 0..<count {
            words[index] = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self))
        }
    }

    private static func store(_ words: UnsafeMutablePointer<UInt32>, into bytes: UnsafeMutableRawPointer, words count: Int) {
        for index in 0..<count {
            bytes.storeBytes(of: words[index].littleEndian, toByteOffset: index * 4, as: UInt32.self)
        }
    }

    /// scryptROMix on the 32 * r words at `x`, in place. `v` holds N * 32 * r words; `scratch` 32 * r words.
    private static func roMix(
        _ x: UnsafeMutablePointer<UInt32>, v: UnsafeMutablePointer<UInt32>, scratch: UnsafeMutablePointer<UInt32>,
        n: Int, r: Int
    ) {
        let words = 32 * r
        for i in 0..<n {
            (v + i * words).update(from: x, count: words)
            blockMix(x, scratch: scratch, r: r)
        }
        let last = (2 * r - 1) * 16
        for _ in 0..<n {
            // Integerify: the first word of the last 64-byte block, mod N (N is a power of two ≤ 2^32).
            let j = Int(x[last]) & (n - 1)
            let vj = v + j * words
            for k in 0..<words { x[k] ^= vj[k] }
            blockMix(x, scratch: scratch, r: r)
        }
    }

    /// scryptBlockMix on the 2r 64-byte blocks at `b`, in place.
    private static func blockMix(_ b: UnsafeMutablePointer<UInt32>, scratch y: UnsafeMutablePointer<UInt32>, r: Int) {
        var t = loadBlock(b + (2 * r - 1) * 16)
        for i in 0..<(2 * r) {
            t = salsa20_8(t ^ loadBlock(b + i * 16))
            // Even blocks go to the first half of the output, odd blocks to the second half.
            storeBlock(t, to: y + ((i & 1) * r + i / 2) * 16)
        }
        b.update(from: y, count: 32 * r)
    }

    private static func salsa20_8(_ words: UnsafeMutablePointer<UInt32>) {
        storeBlock(salsa20_8(loadBlock(words)), to: words)
    }

    @inline(__always)
    private static func loadBlock(_ words: UnsafeMutablePointer<UInt32>) -> SIMD16<UInt32> {
        UnsafeRawPointer(words).loadUnaligned(as: SIMD16<UInt32>.self)
    }

    @inline(__always)
    private static func storeBlock(_ block: SIMD16<UInt32>, to words: UnsafeMutablePointer<UInt32>) {
        UnsafeMutableRawPointer(words).storeBytes(of: block, as: SIMD16<UInt32>.self)
    }

    @inline(__always)
    private static func rotl(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value &<< count) | (value &>> (32 &- count))
    }

    private static func salsa20_8(_ input: SIMD16<UInt32>) -> SIMD16<UInt32> {
        var x0 = input[0], x1 = input[1], x2 = input[2], x3 = input[3]
        var x4 = input[4], x5 = input[5], x6 = input[6], x7 = input[7]
        var x8 = input[8], x9 = input[9], x10 = input[10], x11 = input[11]
        var x12 = input[12], x13 = input[13], x14 = input[14], x15 = input[15]
        for _ in 0..<4 {
            // Columns.
            x4 ^= rotl(x0 &+ x12, 7); x8 ^= rotl(x4 &+ x0, 9)
            x12 ^= rotl(x8 &+ x4, 13); x0 ^= rotl(x12 &+ x8, 18)
            x9 ^= rotl(x5 &+ x1, 7); x13 ^= rotl(x9 &+ x5, 9)
            x1 ^= rotl(x13 &+ x9, 13); x5 ^= rotl(x1 &+ x13, 18)
            x14 ^= rotl(x10 &+ x6, 7); x2 ^= rotl(x14 &+ x10, 9)
            x6 ^= rotl(x2 &+ x14, 13); x10 ^= rotl(x6 &+ x2, 18)
            x3 ^= rotl(x15 &+ x11, 7); x7 ^= rotl(x3 &+ x15, 9)
            x11 ^= rotl(x7 &+ x3, 13); x15 ^= rotl(x11 &+ x7, 18)
            // Rows.
            x1 ^= rotl(x0 &+ x3, 7); x2 ^= rotl(x1 &+ x0, 9)
            x3 ^= rotl(x2 &+ x1, 13); x0 ^= rotl(x3 &+ x2, 18)
            x6 ^= rotl(x5 &+ x4, 7); x7 ^= rotl(x6 &+ x5, 9)
            x4 ^= rotl(x7 &+ x6, 13); x5 ^= rotl(x4 &+ x7, 18)
            x11 ^= rotl(x10 &+ x9, 7); x8 ^= rotl(x11 &+ x10, 9)
            x9 ^= rotl(x8 &+ x11, 13); x10 ^= rotl(x9 &+ x8, 18)
            x12 ^= rotl(x15 &+ x14, 7); x13 ^= rotl(x12 &+ x15, 9)
            x14 ^= rotl(x13 &+ x12, 13); x15 ^= rotl(x14 &+ x13, 18)
        }
        let mixed = SIMD16<UInt32>(x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15)
        return mixed &+ input
    }
}
