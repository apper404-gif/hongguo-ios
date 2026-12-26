import Foundation
import CommonCrypto

// CENC (cenc-aes-ctr) progressive MP4 解密：
// senc 在 stbl，样本位置由 stsz/stsc/stco(co64) 算出，AES-CTR 原地解密，
// encv/enca 还原原始格式，sinf/senc/saiz/saio 置 free。
enum CENCDecrypt {
    struct Box { var type: String; var start: Int; var size: Int; var header: Int
        var body: Int { start + header }
        var end: Int { start + size }
    }
    static func boxes(_ d: Data, _ from: Int, _ to: Int) -> [Box] {
        var out: [Box] = []; var p = from
        while p + 8 <= to {
            var size = Int(read32(d, p))
            let type = String(bytes: d[(p + 4)..<(p + 8)], encoding: .ascii) ?? ""
            var header = 8
            if size == 1 { size = Int(read64(d, p + 8)); header = 16 }
            else if size == 0 { size = to - p }
            if size < header || p + size > to { break }
            out.append(Box(type: type, start: p, size: size, header: header))
            p += size
        }
        return out
    }
    static func find(_ d: Data, _ box: Box, _ path: [String]) -> Box? {
        var cur = box
        for name in path {
            guard let next = boxes(d, cur.body, cur.end).first(where: { $0.type == name })
            else { return nil }
            cur = next
        }
        return cur
    }
    static func read32(_ d: Data, _ p: Int) -> UInt32 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: p, as: UInt32.self).bigEndian }
    }
    static func read64(_ d: Data, _ p: Int) -> UInt64 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: p, as: UInt64.self).bigEndian }
    }
    static func read16(_ d: Data, _ p: Int) -> UInt16 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: p, as: UInt16.self).bigEndian }
    }

    struct Sample { var offset: Int; var size: Int; var iv: [UInt8]
        var subs: [(clear: Int, enc: Int)]? }

    static func decrypt(data: Data, keyHex: String) -> Data? {
        var key = [UInt8](); var hex = keyHex
        while hex.count >= 2 {
            key.append(UInt8(String(hex.prefix(2)), radix: 16) ?? 0)
            hex = String(hex.dropFirst(2))
        }
        guard key.count == 16 else { return nil }
        var d = data
        guard let moov = boxes(d, 0, d.count).first(where: { $0.type == "moov" })
        else { return nil }
        var samples: [Sample] = []
        for trak in boxes(d, moov.body, moov.end) where trak.type == "trak" {
            samples += parseTrak(&d, trak, moovOffset: moov.start)
        }
        for s in samples { decryptSample(&d, s, key: key) }
        return d
    }

    static func parseTrak(_ d: inout Data, _ trak: Box, moovOffset: Int) -> [Sample] {
        guard let stbl = find(d, trak, ["mdia", "minf", "stbl"]),
              let stsd = boxes(d, stbl.body, stbl.end).first(where: { $0.type == "stsd" }),
              let entry = boxes(d, stsd.body + 8, stsd.end).first,
              entry.type == "encv" || entry.type == "enca" else { return [] }
        var start = entry.type == "encv" ? 78 : 28
        if entry.type == "enca" {
            switch read16(d, entry.body + 8) {
            case 1: start += 16
            case 2: start += 36
            default: break
            }
        }
        var format = entry.type == "encv" ? "hvc1" : "mp4a"
        var ivSize = 0
        var constIV: [UInt8] = []
        var isProtected = false
        for b in boxes(d, entry.body + start, entry.end) where b.type == "sinf" {
            if let frma = boxes(d, b.body, b.end).first(where: { $0.type == "frma" }) {
                format = String(bytes: d[frma.body..<(frma.body + 4)], encoding: .ascii) ?? format
            }
            if let tenc = find(d, b, ["schi", "tenc"]) {
                isProtected = d[tenc.body + 6] != 0
                ivSize = Int(d[tenc.body + 7])
                if isProtected && ivSize == 0 && tenc.size - tenc.header >= 25 {
                    let n = Int(d[tenc.body + 24])
                    constIV = [UInt8](d[(tenc.body + 25)..<(tenc.body + 25 + n)])
                }
            }
            d.replaceSubrange((b.start + 4)..<(b.start + 8), with: Array("free".utf8))
        }
        d.replaceSubrange((entry.start + 4)..<(entry.start + 8), with: Array(format.utf8))
        guard isProtected else { return [] }

        var sizes: [Int] = []
        var stsc: [(firstChunk: Int, perChunk: Int)] = []
        var chunkOffsets: [Int] = []
        var ivs: [[UInt8]] = []
        var subsList: [[(clear: Int, enc: Int)]?] = []
        var hasSenc = false
        var saizDefault = 0; var saizSizes: [Int] = []; var saioOffsets: [Int] = []

        for b in boxes(d, stbl.body, stbl.end) {
            switch b.type {
            case "stsz":
                let fixed = Int(read32(d, b.body + 4))
                let n = Int(read32(d, b.body + 8))
                sizes = (0..<n).map { fixed != 0 ? fixed : Int(read32(d, b.body + 12 + 4 * $0)) }
            case "stsc":
                let n = Int(read32(d, b.body + 4))
                for k in 0..<n {
                    let e = b.body + 8 + 12 * k
                    stsc.append((Int(read32(d, e)), Int(read32(d, e + 4))))
                }
            case "stco", "co64":
                let n = Int(read32(d, b.body + 4))
                let w = b.type == "co64" ? 8 : 4
                chunkOffsets = (0..<n).map {
                    w == 4 ? Int(read32(d, b.body + 8 + 4 * $0))
                           : Int(read64(d, b.body + 8 + 8 * $0))
                }
            case "senc":
                hasSenc = true
                let flags = Int(read32(d, b.body)) & 0xFFFFFF
                let n = Int(read32(d, b.body + 4))
                var p = b.body + 8
                for _ in 0..<n {
                    if ivSize > 0 {
                        ivs.append([UInt8](d[p..<(p + ivSize)])); p += ivSize
                    } else { ivs.append(constIV) }
                    if flags & 2 != 0 {
                        let m = Int(read16(d, p)); p += 2
                        var subs: [(Int, Int)] = []
                        for _ in 0..<m {
                            subs.append((Int(read16(d, p)), Int(read32(d, p + 2)))); p += 6
                        }
                        subsList.append(subs)
                    } else { subsList.append(nil) }
                }
                d.replaceSubrange((b.start + 4)..<(b.start + 8), with: Array("free".utf8))
            case "saiz":
                var p = b.body + 4
                if d[b.body + 3] & 1 != 0 { p += 8 }
                saizDefault = Int(d[p])
                let n = Int(read32(d, p + 1))
                if saizDefault == 0 {
                    saizSizes = (0..<n).map { Int(d[p + 5 + $0]) }
                }
                d.replaceSubrange((b.start + 4)..<(b.start + 8), with: Array("free".utf8))
            case "saio":
                var p = b.body + 4
                if d[b.body + 3] & 1 != 0 { p += 8 }
                let n = Int(read32(d, p))
                let w = d[b.body] == 1 ? 8 : 4
                saioOffsets = (0..<n).map {
                    w == 4 ? Int(read32(d, p + 4 + 4 * $0))
                           : Int(read64(d, p + 4 + 8 * $0))
                }
                d.replaceSubrange((b.start + 4)..<(b.start + 8), with: Array("free".utf8))
            default: break
            }
        }

        if !hasSenc, saioOffsets.count == 1 {
            // IV 信息在 saio 指向的位置
            var p = saioOffsets[0]
            for k in 0..<sizes.count {
                let infoSize = saizDefault != 0 ? saizDefault
                    : (k < saizSizes.count ? saizSizes[k] : ivSize)
                let startP = p
                if ivSize > 0 {
                    ivs.append([UInt8](d[p..<(p + ivSize)])); p += ivSize
                } else { ivs.append(constIV) }
                if infoSize > ivSize {
                    let m = Int(read16(d, p)); p += 2
                    var subs: [(Int, Int)] = []
                    for _ in 0..<m {
                        subs.append((Int(read16(d, p)), Int(read32(d, p + 2)))); p += 6
                    }
                    subsList.append(subs)
                } else { subsList.append(nil) }
                p = startP + infoSize
            }
        }

        // stsc/stco 算每个样本文件偏移
        var samples: [Sample] = []
        var sampleIndex = 0
        for (chunkIdx, chunkOffset) in chunkOffsets.enumerated() {
            let chunkNo = chunkIdx + 1
            var perChunk = 0
            for e in stsc where e.firstChunk <= chunkNo { perChunk = e.perChunk }
            var offset = chunkOffset
            for _ in 0..<perChunk {
                guard sampleIndex < sizes.count else { break }
                let size = sizes[sampleIndex]
                samples.append(Sample(
                    offset: offset, size: size,
                    iv: sampleIndex < ivs.count ? ivs[sampleIndex] : constIV,
                    subs: sampleIndex < subsList.count ? subsList[sampleIndex] : nil))
                offset += size
                sampleIndex += 1
            }
        }
        return samples
    }

    static func decryptSample(_ d: inout Data, _ s: Sample, key: [UInt8]) {
        guard s.offset + s.size <= d.count, s.size > 0 else { return }
        var iv = s.iv
        while iv.count < 16 { iv.append(0) }
        var cryptor: CCCryptorRef?
        let status = CCCryptorCreateWithMode(CCOperation(kCCEncrypt),
                                             CCMode(kCCModeCTR),
                                             CCAlgorithm(kCCAlgorithmAES),
                                             CCPadding(ccNoPadding),
                                             iv, key, key.count,
                                             nil, 0, 0,
                                             CCModeOptions(kCCModeOptionCTR_BE),
                                             &cryptor)
        guard status == CCCryptorStatus(kCCSuccess), let cryptor else { return }
        defer { CCCryptorRelease(cryptor) }
        func cryptRange(_ start: Int, _ length: Int) {
            guard length > 0, start + length <= d.count else { return }
            var out = [UInt8](repeating: 0, count: length)
            var moved = 0
            let input = [UInt8](d[start..<(start + length)])
            CCCryptorUpdate(cryptor, input, length, &out, length, &moved)
            d.replaceSubrange(start..<(start + length), with: out)
        }
        if let subs = s.subs {
            var p = s.offset
            for sub in subs {
                p += sub.clear
                cryptRange(p, sub.enc)
                p += sub.enc
            }
        } else {
            cryptRange(s.offset, s.size)
        }
    }
}
