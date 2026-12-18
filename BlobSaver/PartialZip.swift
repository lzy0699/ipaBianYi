import Foundation
import Compression

enum ZipError: LocalizedError {
    case network(String), format(String)
    var errorDescription: String? {
        switch self {
        case .network(let s): return "网络错误：\(s)"
        case .format(let s): return "IPSW 解析失败：\(s)"
        }
    }
}

// MARK: - 字节读取（越界返回 0，避免崩溃）
private func u16(_ b: [UInt8], _ o: Int) -> Int {
    guard o >= 0, o + 2 <= b.count else { return 0 }
    return Int(b[o]) | (Int(b[o + 1]) << 8)
}
private func u32(_ b: [UInt8], _ o: Int) -> UInt64 {
    guard o >= 0, o + 4 <= b.count else { return 0 }
    var v: UInt64 = 0
    for i in 0..<4 { v |= UInt64(b[o + i]) << UInt64(8 * i) }
    return v
}
private func u64(_ b: [UInt8], _ o: Int) -> UInt64 {
    guard o >= 0, o + 8 <= b.count else { return 0 }
    var v: UInt64 = 0
    for i in 0..<8 { v |= UInt64(b[o + i]) << UInt64(8 * i) }
    return v
}

/// 通过 HTTP Range 只下载 IPSW(zip) 中的某一个文件
struct PartialZip {
    let url: URL

    private func get(_ range: String) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue("bytes=" + range, forHTTPHeaderField: "Range")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 60
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw ZipError.network("无效响应") }
        guard http.statusCode == 206 else {
            throw ZipError.network("HTTP \(http.statusCode)（服务器不支持 Range 请求？）")
        }
        return data
    }

    func extract(_ target: String) async throws -> Data {
        // 1. 读取文件尾部，定位 End Of Central Directory
        let tail = [UInt8](try await get("-66000"))
        var eocd = -1
        var i = tail.count - 22
        while i >= 0 {
            if u32(tail, i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.format("找不到 EOCD") }

        var cdSize = u32(tail, eocd + 12)
        var cdOffset = u32(tail, eocd + 16)
        let entryCount16 = u16(tail, eocd + 10)

        // 2. zip64（新版 IPSW 超过 4GB）
        if cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF || entryCount16 == 0xFFFF {
            guard eocd >= 20, u32(tail, eocd - 20) == 0x07064b50 else {
                throw ZipError.format("找不到 zip64 定位记录")
            }
            let off64 = u64(tail, eocd - 20 + 8)
            let z = [UInt8](try await get("\(off64)-\(off64 + 55)"))
            guard z.count >= 56, u32(z, 0) == 0x06064b50 else { throw ZipError.format("zip64 EOCD 无效") }
            cdSize = u64(z, 40)
            cdOffset = u64(z, 48)
        }
        guard cdSize > 0 else { throw ZipError.format("中央目录为空") }

        // 3. 下载中央目录并查找目标文件
        let cd = [UInt8](try await get("\(cdOffset)-\(cdOffset + cdSize - 1)"))
        var p = 0
        var found: (method: Int, comp: UInt64, size: UInt64, off: UInt64)?
        while p + 46 <= cd.count, u32(cd, p) == 0x02014b50 {
            let method = u16(cd, p + 10)
            var comp = u32(cd, p + 20)
            var size = u32(cd, p + 24)
            let nameLen = u16(cd, p + 28)
            let extraLen = u16(cd, p + 30)
            let commentLen = u16(cd, p + 32)
            var off = u32(cd, p + 42)
            let nameStart = p + 46
            guard nameStart + nameLen + extraLen + commentLen <= cd.count else { break }
            let name = String(decoding: cd[nameStart..<nameStart + nameLen], as: UTF8.self)
            if name == target {
                if size == 0xFFFF_FFFF || comp == 0xFFFF_FFFF || off == 0xFFFF_FFFF {
                    var q = nameStart + nameLen
                    let end = q + extraLen
                    while q + 4 <= end {
                        let id = u16(cd, q), sz = u16(cd, q + 2)
                        if id == 0x0001 {
                            var r = q + 4
                            if size == 0xFFFF_FFFF { size = u64(cd, r); r += 8 }
                            if comp == 0xFFFF_FFFF { comp = u64(cd, r); r += 8 }
                            if off == 0xFFFF_FFFF { off = u64(cd, r); r += 8 }
                            break
                        }
                        q += 4 + sz
                    }
                }
                found = (method, comp, size, off)
                break
            }
            p = nameStart + nameLen + extraLen + commentLen
        }
        guard let e = found else { throw ZipError.format("IPSW 中没有 \(target)") }

        // 4. 读取本地文件头以确定数据起点
        let lh = [UInt8](try await get("\(e.off)-\(e.off + 29)"))
        guard lh.count >= 30, u32(lh, 0) == 0x04034b50 else { throw ZipError.format("本地文件头无效") }
        let dataStart = e.off + 30 + UInt64(u16(lh, 26)) + UInt64(u16(lh, 28))
        guard e.comp > 0 else { throw ZipError.format("文件为空") }
        let raw = try await get("\(dataStart)-\(dataStart + e.comp - 1)")

        // 5. 解压
        switch e.method {
        case 0:
            return raw
        case 8:
            return try Self.inflate(raw, expected: Int(e.size))
        default:
            throw ZipError.format("不支持的压缩方式 \(e.method)")
        }
    }

    /// Apple 的 COMPRESSION_ZLIB 即 raw deflate，与 zip 内的 method 8 一致
    private static func inflate(_ data: Data, expected: Int) throws -> Data {
        var out = Data(count: expected)
        let n: Int = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                guard let d = dst.bindMemory(to: UInt8.self).baseAddress,
                      let s = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(d, expected, s, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n == expected else { throw ZipError.format("解压失败") }
        return out
    }
}
