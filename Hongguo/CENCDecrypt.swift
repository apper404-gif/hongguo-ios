import Foundation
import CommonCrypto

// CENC (cenc-aes-ctr) MP4 原地解密：解析 senc/trun，AES-CTR 解密样本，
// encv/enca 还原为原始格式，sinf 置为 free，交给 AVPlayer 播放。
enum CENCDecrypt {
    struct Box { var type: String; var start: Int; var size: Int; var header: Int }

    static func boxes(_ d: Data, _ from: Int, _ to: Int) -> [Box] {
        var out: [Box] = []
        var p = from
        while p + 8 <= to {
            var size = Int(read32(d, p))
            let type = String(bytes: d[(p + 4)..<(p + 8)], encoding: .ascii) ?? ""
            var header = 8
            if size == 1 {
                size = Int(read64(d, p + 8)); header = 16
            } else if size == 0 {
                size = to - p
            }
            if size < header || p + size > to { break }
            out.append(Box(type: type, start: p, size: size, header: header))
            p += size
        }
        return out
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

    struct SampleInfo { var iv: [UInt8]; var subs: [(clear: Int, enc: Int)] }
    struct TrunInfo { var dataOffset: Int?; var sizes: [Int] }
    struct TrafInfo {
        var moofStart: Int
        var baseDataOffset: Int?
        var defaultSampleSize: Int = 0
        var truns: [TrunInfo] = []
        var senc: [SampleInfo] = []
    }

    static func decrypt(data: Data, keyHex: String) -> Data? {
        var key = [UInt8]()
        var hex = keyHex
        while hex.count >= 2 {
            let s = String(hex.prefix(2)); hex = String(hex.dropFirst(2))
            key.append(UInt8(s, radix: 16) ?? 0)
        }
        guard key.count == 16 else { return nil }
        var d = data
        var ivSize = 8
        var trafs: [TrafInfo] = []

        func walk(_ from: Int, _ to: Int, moofStart: Int?) {
            for b in boxes(d, from, to) {
                let body = b.start + b.header
                let end = b.start + b.size
                switch b.type {
                case "moov", "trak", "mdia", "minf", "stbl", "edts", "dinf":
                    walk(body, end, moofStart: moofStart)
                case "moof":
                    walk(body, end, moofStart: b.start)
                case "traf":
                    var t = TrafInfo(moofStart: moofStart ?? 0)
                    parseTraf(d, body, end, &t, ivSize)
                    trafs.append(t)
                case "stsd":
                    // version/flags + entry_count 后是样本条目
                    walk(body + 8, end, moofStart: moofStart)
                case "encv", "enca":
                    // 找 sinf/frma 原始格式
                    var original = b.type == "encv" ? "hvc1" : "mp4a"
                    for child in boxes(d, body + (b.type == "encv" ? 78 : 36), end) where child.type == "sinf" {
                        for c2 in boxes(d, child.start + child.header, child.start + child.size) {
                            if c2.type == "frma" {
                                original = String(bytes: d[(c2.start + c2.header)..<(c2.start + c2.header + 4)],
                                                  encoding: .ascii) ?? original
                            }
                            if c2.type == "schi" {
                                for c3 in boxes(d, c2.start + c2.header, c2.start + c2.size) where c3.type == "tenc" {
                                    // version/flags(4) reserved(1) cryptByteBlock(1) isProtected(1) Per_Sample_IV_Size(1)
                                    let p = c3.start + c3.header
                                    if p + 8 <= c3.start + c3.size { ivSize = Int(d[p + 7]) }
                                }
                            }
                        }
                        // sinf 置为 free
                        d.replaceSubrange((child.start + 4)..<(child.start + 8), with: Array("free".utf8))
                    }
                    d.replaceSubrange((b.start + 4)..<(b.start + 8), with: Array(original.utf8))
                default:
                    break
                }
            }
        }
        walk(0, d.count, moofStart: nil)

        // 按 traf 顺序解密
        for t in trafs {
            var sampleIndex = 0
            var runningOffset: Int? = nil
            for trun in t.truns {
                var offset: Int
                if let dataOff = trun.dataOffset {
                    offset = (t.baseDataOffset ?? t.moofStart) + dataOff
                } else if let r = runningOffset {
                    offset = r
                } else {
                    offset = t.baseDataOffset ?? t.moofStart
                }
                for size in trun.sizes {
                    let sampleSize = size > 0 ? size : t.defaultSampleSize
                    if sampleIndex < t.senc.count, sampleSize > 0,
                       offset + sampleSize <= d.count {
                        decryptSample(&d, offset: offset, size: sampleSize,
                                      info: t.senc[sampleIndex], key: key)
                    }
                    offset += sampleSize
                    sampleIndex += 1
                }
                runningOffset = offset
            }
        }
        return d
    }

    static func parseTraf(_ d: Data, _ from: Int, _ to: Int, _ t: inout TrafInfo, _ ivSize: Int) {
        for b in boxes(d, from, to) {
            let body = b.start + b.header
            switch b.type {
            case "tfhd":
                let flags = Int(read32(d, body)) & 0xFFFFFF
                var p = body + 4 + 4 // version/flags + track_ID
                if flags & 0x000001 != 0 { t.baseDataOffset = Int(read64(d, p)); p += 8 }
                if flags & 0x000002 != 0 { p += 4 }
                if flags & 0x000008 != 0 { p += 4 }
                if flags & 0x000010 != 0 { t.defaultSampleSize = Int(read32(d, p)); p += 4 }
            case "trun":
                let vf = read32(d, body)
                let version = Int(vf >> 24)
                let flags = Int(vf) & 0xFFFFFF
                var p = body + 4
                let count = Int(read32(d, p)); p += 4
                var trun = TrunInfo(dataOffset: nil, sizes: [])
                if flags & 0x000001 != 0 {
                    trun.dataOffset = Int(Int32(bitPattern: read32(d, p))); p += 4
                }
                if flags & 0x000004 != 0 { p += 4 }
                for _ in 0..<count {
                    if flags & 0x000100 != 0 { p += 4 }
                    var size = 0
                    if flags & 0x000200 != 0 { size = Int(read32(d, p)); p += 4 }
                    if flags & 0x000400 != 0 { p += 4 }
                    if flags & 0x000800 != 0 { p += 4 }
                    trun.sizes.append(size)
                }
                _ = version
                t.truns.append(trun)
            case "senc":
                let vf = read32(d, body)
                let flags = Int(vf) & 0xFFFFFF
                var p = body + 4
                let count = Int(read32(d, p)); p += 4
                for _ in 0..<count {
                    var info = SampleInfo(iv: [], subs: [])
                    if ivSize > 0 {
                        info.iv = [UInt8](d[p..<(p + ivSize)]); p += ivSize
                    }
                    if flags & 0x000002 != 0 {
                        let subCount = Int(read16(d, p)); p += 2
                        for _ in 0..<subCount {
                            let clear = Int(read16(d, p)); p += 2
                            let enc = Int(read32(d, p)); p += 4
                            info.subs.append((clear, enc))
                        }
                    }
                    t.senc.append(info)
                }
            default:
                break
            }
        }
    }

    static func decryptSample(_ d: inout Data, offset: Int, size: Int,
                              info: SampleInfo, key: [UInt8]) {
        var iv = info.iv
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
            guard length > 0 else { return }
            var out = [UInt8](repeating: 0, count: length)
            var moved = 0
            let input = [UInt8](d[start..<(start + length)])
            CCCryptorUpdate(cryptor, input, length, &out, length, &moved)
            d.replaceSubrange(start..<(start + length), with: out)
        }

        if info.subs.isEmpty {
            cryptRange(offset, size)
        } else {
            var p = offset
            for s in info.subs {
                p += s.clear
                cryptRange(p, s.enc)
                p += s.enc
            }
        }
    }
}
