import CoreGraphics
import Foundation
import ImageIO

/// Compact (~25-byte) image placeholders (Evan Wallace's ThumbHash algorithm): encoded once on the uploading
/// device for `POST /media` (`X-Fatline-Thumbhash`), stored on the `media` row, and decoded synchronously on
/// frame 0 in `CastPicture` and `StoryViewer` before the real image finishes loading.
enum ThumbHash {
    /// Decoded ~32 px placeholders, keyed by their base64url string. What clears it: automatic eviction
    /// at `countLimit` (256 × ~3 KB ≈ 768 KB) and `clearCache()` on `NetworkModel.forgetEverything()`.
    nonisolated(unsafe) private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 256
        return cache
    }()

    nonisolated static func clearCache() {
        cache.removeAllObjects()
    }

    /// Encodes image bytes (JPEG, PNG, GIF) into an unpadded base64url ThumbHash. Decodes only a ≤64 px
    /// thumbnail with EXIF orientation applied so encoding takes under 1 ms even on 12 MP photos.
    nonisolated static func encode(data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return encode(thumb)
    }

    /// Encodes a `CGImage` into an unpadded base64url ThumbHash.
    nonisolated static func encode(_ image: CGImage) -> String? {
        let srcW = image.width, srcH = image.height
        guard srcW > 0, srcH > 0 else { return nil }
        let scale = min(1.0, 64.0 / Double(max(srcW, srcH)))
        let w = max(1, min(100, Int((Double(srcW) * scale).rounded())))
        let h = max(1, min(100, Int((Double(srcH) * scale).rounded())))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        // Un-premultiply for ThumbHash's straight-alpha RGBA input.
        var i = 0
        while i < rgba.count {
            let a = Int(rgba[i + 3])
            if a > 0 && a < 255 {
                rgba[i] = UInt8(min(255, Int(rgba[i]) * 255 / a))
                rgba[i + 1] = UInt8(min(255, Int(rgba[i + 1]) * 255 / a))
                rgba[i + 2] = UInt8(min(255, Int(rgba[i + 2]) * 255 / a))
            }
            i += 4
        }
        let hash = rgbaToThumbHash(w: w, h: h, rgba: rgba)
        return Data(hash).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Decodes a base64url ThumbHash into a cached `CGImage` (~32 px on its long edge). Returns nil for
    /// malformed input.
    nonisolated static func decode(_ encoded: String) -> CGImage? {
        guard !encoded.isEmpty else { return nil }
        let key = encoded as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let bytes = decodeBase64URL(encoded),
              let (w, h, rgba) = thumbHashToRGBA(hash: bytes) else { return nil }
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                  space: space, bitmapInfo: info, provider: provider, decode: nil,
                                  shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    private nonisolated static func decodeBase64URL(_ text: String) -> [UInt8]? {
        var b64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem == 1 { return nil }
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return [UInt8](data)
    }

    // MARK: Algorithm (Evan Wallace's ThumbHash)

    private nonisolated static func rgbaToThumbHash(w: Int, h: Int, rgba: [UInt8]) -> [UInt8] {
        var avgR: Float = 0, avgG: Float = 0, avgB: Float = 0, avgA: Float = 0
        let count = w * h
        for i in 0..<count {
            let j = i * 4
            let alpha = Float(rgba[j + 3]) / 255.0
            avgR += alpha / 255.0 * Float(rgba[j])
            avgG += alpha / 255.0 * Float(rgba[j + 1])
            avgB += alpha / 255.0 * Float(rgba[j + 2])
            avgA += alpha
        }
        if avgA > 0 {
            avgR /= avgA
            avgG /= avgA
            avgB /= avgA
        }

        let hasAlpha = avgA < Float(count)
        let lLimit = hasAlpha ? 5 : 7
        let lx = max(1, Int((Float(lLimit * w) / Float(max(w, h))).rounded()))
        let ly = max(1, Int((Float(lLimit * h) / Float(max(w, h))).rounded()))

        var l = [Float](repeating: 0, count: count)
        var p = [Float](repeating: 0, count: count)
        var q = [Float](repeating: 0, count: count)
        var a = [Float](repeating: 0, count: count)

        for i in 0..<count {
            let j = i * 4
            let alpha = Float(rgba[j + 3]) / 255.0
            let r = avgR * (1.0 - alpha) + alpha / 255.0 * Float(rgba[j])
            let g = avgG * (1.0 - alpha) + alpha / 255.0 * Float(rgba[j + 1])
            let b = avgB * (1.0 - alpha) + alpha / 255.0 * Float(rgba[j + 2])
            l[i] = (r + g + b) / 3.0
            p[i] = (r + g) / 2.0 - b
            q[i] = r - g
            a[i] = alpha
        }

        func encodeChannel(_ channel: [Float], _ nx: Int, _ ny: Int) -> (Float, [Float], Float) {
            var dc: Float = 0
            var ac: [Float] = []
            var scale: Float = 0
            var fx = [Float](repeating: 0, count: w)
            for cy in 0..<ny {
                var cx = 0
                while cx * ny < nx * (ny - cy) {
                    var f: Float = 0
                    for x in 0..<w {
                        fx[x] = cos(Float.pi / Float(w) * Float(cx) * (Float(x) + 0.5))
                    }
                    for y in 0..<h {
                        let fy = cos(Float.pi / Float(h) * Float(cy) * (Float(y) + 0.5))
                        let row = y * w
                        for x in 0..<w {
                            f += channel[row + x] * fx[x] * fy
                        }
                    }
                    f /= Float(count)
                    if cx > 0 || cy > 0 {
                        ac.append(f)
                        scale = max(scale, abs(f))
                    } else {
                        dc = f
                    }
                    cx += 1
                }
            }
            if scale > 0 {
                for i in 0..<ac.count {
                    ac[i] = 0.5 + 0.5 / scale * ac[i]
                }
            }
            return (dc, ac, scale)
        }

        let (lDC, lAC, lScale) = encodeChannel(l, max(3, lx), max(3, ly))
        let (pDC, pAC, pScale) = encodeChannel(p, 3, 3)
        let (qDC, qAC, qScale) = encodeChannel(q, 3, 3)
        let (aDC, aAC, aScale) = hasAlpha ? encodeChannel(a, 5, 5) : (Float(1), [], Float(0))

        let isLandscape = w > h
        let header24 = Int((63.0 * lDC).rounded())
            | (Int((31.5 + 31.5 * pDC).rounded()) << 6)
            | (Int((31.5 + 31.5 * qDC).rounded()) << 12)
            | (Int((31.0 * lScale).rounded()) << 18)
            | (hasAlpha ? 1 << 23 : 0)
        let header16 = (isLandscape ? ly : lx)
            | (Int((63.0 * pScale).rounded()) << 3)
            | (Int((63.0 * qScale).rounded()) << 9)
            | (isLandscape ? 1 << 15 : 0)

        var hash: [UInt8] = [
            UInt8(header24 & 255),
            UInt8((header24 >> 8) & 255),
            UInt8((header24 >> 16) & 255),
            UInt8(header16 & 255),
            UInt8((header16 >> 8) & 255),
        ]
        if hasAlpha {
            hash.append(UInt8(Int((15.0 * aDC).rounded()) | (Int((15.0 * aScale).rounded()) << 4)))
        }
        var isOdd = false
        for ac in hasAlpha ? [lAC, pAC, qAC, aAC] : [lAC, pAC, qAC] {
            for f in ac {
                let u = UInt8(min(15, max(0, Int((15.0 * f).rounded()))))
                if isOdd {
                    hash[hash.count - 1] |= u << 4
                } else {
                    hash.append(u)
                }
                isOdd.toggle()
            }
        }
        return hash
    }

    private nonisolated static func thumbHashToRGBA(hash: [UInt8]) -> (Int, Int, [UInt8])? {
        guard hash.count >= 5 else { return nil }
        let header24 = Int(hash[0]) | (Int(hash[1]) << 8) | (Int(hash[2]) << 16)
        let header16 = Int(hash[3]) | (Int(hash[4]) << 8)
        let lDC = Float(header24 & 63) / 63.0
        let pDC = Float((header24 >> 6) & 63) / 31.5 - 1.0
        let qDC = Float((header24 >> 12) & 63) / 31.5 - 1.0
        let lScale = Float((header24 >> 18) & 31) / 31.0
        let hasAlpha = (header24 >> 23) != 0
        let pScale = Float((header16 >> 3) & 63) / 63.0
        let qScale = Float((header16 >> 9) & 63) / 63.0
        let isLandscape = (header16 >> 15) != 0
        let lx = max(3, isLandscape ? (hasAlpha ? 5 : 7) : header16 & 7)
        let ly = max(3, isLandscape ? header16 & 7 : (hasAlpha ? 5 : 7))
        if hasAlpha && hash.count < 6 { return nil }
        let aDC = hasAlpha ? Float(hash[5] & 15) / 15.0 : 1.0
        let aScale = hasAlpha ? Float(hash[5] >> 4) / 15.0 : 1.0

        let acStart = hasAlpha ? 6 : 5
        var acIndex = 0
        func decodeChannel(_ nx: Int, _ ny: Int, _ scale: Float) -> [Float]? {
            var ac: [Float] = []
            for cy in 0..<ny {
                var cx = cy > 0 ? 0 : 1
                while cx * ny < nx * (ny - cy) {
                    let byteIndex = acStart + (acIndex >> 1)
                    guard byteIndex < hash.count else { return nil }
                    let nibble = (Int(hash[byteIndex]) >> ((acIndex & 1) << 2)) & 15
                    ac.append((Float(nibble) / 7.5 - 1.0) * scale)
                    acIndex += 1
                    cx += 1
                }
            }
            return ac
        }
        guard let lAC = decodeChannel(lx, ly, lScale),
              let pAC = decodeChannel(3, 3, pScale * 1.25),
              let qAC = decodeChannel(3, 3, qScale * 1.25) else { return nil }
        let aAC: [Float]
        if hasAlpha {
            guard let decoded = decodeChannel(5, 5, aScale) else { return nil }
            aAC = decoded
        } else {
            aAC = []
        }

        let ratio = Float(lx) / Float(ly)
        let w = max(1, Int((ratio > 1 ? 32 : 32 * ratio).rounded()))
        let h = max(1, Int((ratio > 1 ? 32 / ratio : 32).rounded()))
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        // A column's horizontal weights are identical on every row, and vice versa.
        // Preserve Float operation order so the rounded RGBA bytes stay identical.
        func weights(_ length: Int, _ frequencies: Int) -> [SIMD8<Float>] {
            (0..<length).map { position in
                var basis = SIMD8<Float>.zero
                for f in 0..<frequencies {
                    basis[f] = cos(Float.pi / Float(length) * (Float(position) + 0.5) * Float(f))
                }
                return basis
            }
        }
        // One lane per column. Pad the last group and only store pixels inside the image.
        let nx = max(lx, hasAlpha ? 5 : 3)
        let groups = (w + 3) / 4
        var columns = [SIMD4<Float>](repeating: .zero, count: groups * nx)
        for x in 0..<w {
            for f in 0..<nx {
                columns[(x / 4) * nx + f][x % 4] = cos(Float.pi / Float(w) * (Float(x) + 0.5) * Float(f))
            }
        }
        let rows = weights(h, max(ly, hasAlpha ? 5 : 3))
        for y in 0..<h {
            let fy = rows[y]
            for group in 0..<groups {
                var l = SIMD4<Float>(repeating: lDC), p = SIMD4<Float>(repeating: pDC)
                var q = SIMD4<Float>(repeating: qDC), a = SIMD4<Float>(repeating: aDC)
                let base = group * nx
                var j = 0
                for cy in 0..<ly {
                    let fy2 = fy[cy] * 2.0
                    var cx = cy > 0 ? 0 : 1
                    while cx * ly < lx * (ly - cy) {
                        l += lAC[j] * columns[base + cx] * fy2
                        j += 1
                        cx += 1
                    }
                }
                j = 0
                for cy in 0..<3 {
                    let fy2 = fy[cy] * 2.0
                    var cx = cy > 0 ? 0 : 1
                    while cx < 3 - cy {
                        let f = columns[base + cx] * fy2
                        p += pAC[j] * f
                        q += qAC[j] * f
                        j += 1
                        cx += 1
                    }
                }
                if hasAlpha {
                    j = 0
                    for cy in 0..<5 {
                        let fy2 = fy[cy] * 2.0
                        var cx = cy > 0 ? 0 : 1
                        while cx < 5 - cy {
                            a += aAC[j] * columns[base + cx] * fy2
                            j += 1
                            cx += 1
                        }
                    }
                }
                let b = l - (Float(2) / 3) * p
                let r = (3.0 * l - b + q) / 2.0
                let g = r - q
                for lane in 0..<min(4, w - group * 4) {
                    let alpha = min(1, max(0, a[lane]))
                    let out = (y * w + group * 4 + lane) * 4
                    // Premultiplied RGBA8 for direct CGImage compositing.
                    rgba[out] = UInt8((min(1, max(0, r[lane])) * alpha * 255).rounded())
                    rgba[out + 1] = UInt8((min(1, max(0, g[lane])) * alpha * 255).rounded())
                    rgba[out + 2] = UInt8((min(1, max(0, b[lane])) * alpha * 255).rounded())
                    rgba[out + 3] = UInt8((alpha * 255).rounded())
                }
            }
        }
        return (w, h, rgba)
    }
}
