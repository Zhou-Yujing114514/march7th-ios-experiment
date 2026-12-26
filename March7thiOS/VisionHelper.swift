import Foundation
import UIKit
import Vision

/// 归一化裁剪区域（与 m7a 的 crop=(left/1920, top/1080, width/1920, height/1080) 一致）
struct Crop {
    let x: Double, y: Double, w: Double, h: Double
    static let full = Crop(x: 0, y: 0, w: 1, h: 1)
    static func make(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> Crop {
        Crop(x: x / 1920, y: y / 1080, w: w / 1920, h: h / 1080)
    }
}

/// 画面识别：Apple Vision OCR + 灰度归一化互相关模板匹配 + 红点检测。
/// 返回坐标均为归一化 (0..1, 左上角原点)，与 crop 参数口径一致。
enum VisionHelper {

    struct OCRHit {
        let text: String
        /// 归一化中心点（左上原点）
        let center: CGPoint
        /// 归一化文本框（左上原点）
        let box: CGRect
        let confidence: Float
    }

    /// 用 Vision 识别简体中文/英文，返回每条文字及其归一化坐标。
    static func recognizeText(in image: UIImage, crop: Crop? = nil) async -> [OCRHit] {
        let source = crop.map { cropImage(image, crop: $0) } ?? image
        guard let cgImage = source.cgImage else { return [] }
        return await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, _ in
                guard let observations = request.results as? [VNRecognizedTextObservation] else {
                    continuation.resume(returning: [])
                    return
                }
                let hits: [OCRHit] = observations.compactMap { obs in
                    guard let candidate = obs.topCandidates(1).first else { return nil }
                    let b = obs.boundingBox // Vision 原点在左下角
                    let box = CGRect(x: b.minX, y: 1.0 - b.maxY, width: b.width, height: b.height)
                    return OCRHit(text: candidate.string,
                                  center: CGPoint(x: box.midX, y: box.midY),
                                  box: box,
                                  confidence: candidate.confidence)
                }
                continuation.resume(returning: hits)
            }
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try? handler.perform([request])
        }
    }

    /// 在画面（可限定 crop）中查找文字，返回匹配项的归一化中心点（全帧坐标）。
    static func findText(_ target: String, in image: UIImage,
                         crop: Crop? = nil, contains: Bool = true) async -> CGPoint? {
        let hits = await recognizeText(in: image, crop: crop)
        let needle = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = hits.filter { hit in
            contains ? hit.text.contains(needle) : hit.text == needle
        }.sorted { $0.confidence > $1.confidence }
        guard let hit = matched.first else { return nil }
        if let crop {
            return CGPoint(x: crop.x + hit.center.x * crop.w,
                           y: crop.y + hit.center.y * crop.h)
        }
        return hit.center
    }

    /// 查找任意一组文字（include 语义），返回 (命中文本, 全帧归一化中心点)。
    static func findAnyText(_ targets: [String], in image: UIImage,
                            crop: Crop? = nil, contains: Bool = true) async -> (String, CGPoint)? {
        let hits = await recognizeText(in: image, crop: crop)
        for target in targets {
            let needle = target.trimmingCharacters(in: .whitespacesAndNewlines)
            if let hit = hits.filter({ contains ? $0.text.contains(needle) : $0.text == needle })
                .max(by: { $0.confidence < $1.confidence }) {
                let point = crop.map {
                    CGPoint(x: $0.x + hit.center.x * $0.w, y: $0.y + hit.center.y * $0.h)
                } ?? hit.center
                return (target, point)
            }
        }
        return nil
    }

    /// 多尺度灰度模板匹配（归一化互相关），返回全帧归一化矩形。
    static func findTemplate(_ template: UIImage, in image: UIImage,
                             crop: Crop? = Crop.full,
                             threshold: Float = 0.85,
                             scales: [Float] = [1.0],
                             step: Int = 2) -> CGRect? {
        let region = crop.map { cropImage(image, crop: $0) } ?? image
        guard let src = grayBuffer(region), let tpl = grayBuffer(template) else { return nil }
        let maxW = src.width, maxH = src.height
        guard maxW > 0, maxH > 0 else { return nil }

        var best: Float = threshold
        var bestRect: CGRect?

        for scale in scales {
            let tw = max(1, Int(round(Double(tpl.width) * Double(scale))))
            let th = max(1, Int(round(Double(tpl.height) * Double(scale))))
            guard tw <= maxW, th <= maxH else { continue }
            let scaled = scale == 1.0 ? tpl : resizeGray(tpl, toWidth: tw, height: th)
            guard let score = matchSingle(scaled, in: src, threshold: best, step: step) else { continue }
            let rect = CGRect(x: Double(score.x) / Double(maxW),
                              y: Double(score.y) / Double(maxH),
                              width: Double(tw) / Double(maxW),
                              height: Double(th) / Double(maxH))
            best = score.value
            if let crop {
                bestRect = CGRect(x: crop.x + rect.minX * crop.w,
                                  y: crop.y + rect.minY * crop.h,
                                  width: rect.width * crop.w,
                                  height: rect.height * crop.h)
            } else {
                bestRect = rect
            }
        }
        return bestRect
    }

    /// 复刻 m7a menu_alert.red_dot_present：检测红色圆底 + 白色中心的小红点。
    static func redDotPresent(in image: UIImage, crop: Crop? = nil) -> Bool {
        let region = crop.map { cropImage(image, crop: $0) } ?? image
        guard let cg = region.cgImage else { return false }
        let w = cg.width, h = cg.height
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

        var visited = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                if visited[i] || !isRedDotPixel(raw, i) { continue }
                var queue = [i]
                visited[i] = true
                var minX = x, maxX = x, minY = y, maxY = y, count = 0
                var q = 0
                while q < queue.count {
                    let p = queue[q]; q += 1
                    let px = p % w, py = p / w
                    count += 1
                    minX = min(minX, px); maxX = max(maxX, px)
                    minY = min(minY, py); maxY = max(maxY, py)
                    for (dx, dy) in [(1,0),(-1,0),(0,1),(0,-1)] {
                        let nx = px + dx, ny = py + dy
                        guard nx >= 0, nx < w, ny >= 0, ny < h else { continue }
                        let ni = ny * w + nx
                        if !visited[ni] && isRedDotPixel(raw, ni) {
                            visited[ni] = true
                            queue.append(ni)
                        }
                    }
                }
                let bw = maxX - minX + 1, bh = maxY - minY + 1
                guard bw >= 9, bw <= 38, bh >= 9, bh <= 38,
                      Double(bw) / Double(bh) >= 0.75, Double(bw) / Double(bh) <= 1.33 else { continue }
                let fill = Double(count) / Double(bw * bh)
                guard fill >= 0.53, fill <= 0.89 else { continue }
                let cy0 = minY + bh / 4, cy1 = min(minY + bh * 3 / 4, h - 1)
                let cx0 = minX + bw / 3, cx1 = min(minX + bw * 2 / 3, w - 1)
                var hasWhite = false
                for cy in cy0...cy1 {
                    for cx in cx0...cx1 {
                        let k = (cy * w + cx) * 4
                        if raw[k] >= 190 && raw[k+1] >= 190 && raw[k+2] >= 190 { hasWhite = true; break }
                    }
                    if hasWhite { break }
                }
                if hasWhite { return true }
            }
        }
        return false
    }

    /// 复刻 mail.py 判断「全部领取」按钮是否高亮可领（非置灰）。
    static func isClaimButtonHighlighted(in image: UIImage, rect: CGRect) -> Bool {
        let cropped = cropImage(image, crop: Crop(x: rect.minX, y: rect.minY,
                                                  w: rect.width, h: rect.height))
        guard let cg = cropped.cgImage else { return false }
        let w = cg.width, h = cg.height
        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var grayish = 0, warm = 0, total = 0
        for i in 0..<(w * h) {
            let r = Int(raw[i * 4]), g = Int(raw[i * 4 + 1]), b = Int(raw[i * 4 + 2])
            let bright = max(r, g, b), dark = min(r, g, b)
            if dark >= 145 && bright - dark <= 35 { grayish += 1 }
            if r > 180 && g > 125 && b < 155 { warm += 1 }
            total += 1
        }
        guard total > 0 else { return false }
        return Double(grayish) / Double(total) < 0.10 && Double(warm) / Double(total) >= 0.25
    }

    // MARK: - 内部实现

    private static func isRedDotPixel(_ raw: [UInt8], _ i: Int) -> Bool {
        let r = Int(raw[i * 4]), g = Int(raw[i * 4 + 1]), b = Int(raw[i * 4 + 2])
        return r >= 155 && r - g >= 75 && r - b >= 60
    }

    private static func cropImage(_ image: UIImage, crop: Crop) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let x = max(0, min(cg.width - 1, Int(crop.x * Double(cg.width))))
        let y = max(0, min(cg.height - 1, Int(crop.y * Double(cg.height))))
        let w = max(1, min(cg.width - x, Int(crop.w * Double(cg.width))))
        let h = max(1, min(cg.height - y, Int(crop.h * Double(cg.height))))
        guard let cut = cg.cropping(to: CGRect(x: x, y: y, width: w, height: h)) else { return image }
        return UIImage(cgImage: cut, scale: image.scale, orientation: image.imageOrientation)
    }

    private struct GrayBuffer {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    private static func grayBuffer(_ image: UIImage) -> GrayBuffer? {
        guard let cg = image.cgImage else { return nil }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        let bytesPerRow = w * 4
        var raw = [UInt8](repeating: 0, count: bytesPerRow * h)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &raw, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                  space: colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var gray = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let r = Int(raw[i * 4])
            let g = Int(raw[i * 4 + 1])
            let b = Int(raw[i * 4 + 2])
            gray[i] = UInt8((r * 299 + g * 587 + b * 114) / 1000)
        }
        return GrayBuffer(width: w, height: h, pixels: gray)
    }

    private static func resizeGray(_ src: GrayBuffer, toWidth tw: Int, height th: Int) -> GrayBuffer {
        var out = [UInt8](repeating: 0, count: tw * th)
        for y in 0..<th {
            let sy = min(src.height - 1, Int(Double(y) * Double(src.height) / Double(th)))
            for x in 0..<tw {
                let sx = min(src.width - 1, Int(Double(x) * Double(src.width) / Double(tw)))
                out[y * tw + x] = src.pixels[sy * src.width + sx]
            }
        }
        return GrayBuffer(width: tw, height: th, pixels: out)
    }

    private static func matchSingle(_ tpl: GrayBuffer, in src: GrayBuffer,
                                    threshold: Float, step: Int) -> (value: Float, x: Int, y: Int)? {
        let tw = tpl.width, th = tpl.height
        guard tw > 0, th > 0, src.width >= tw, src.height >= th else { return nil }
        var tplMean: Float = 0
        for v in tpl.pixels { tplMean += Float(v) }
        tplMean /= Float(tpl.pixels.count)
        var tplNorm: Float = 0
        for v in tpl.pixels { let d = Float(v) - tplMean; tplNorm += d * d }
        tplNorm = sqrt(tplNorm)
        guard tplNorm > 1e-4 else { return nil }

        var best = threshold
        var bestX = -1, bestY = -1
        let maxX = src.width - tw, maxY = src.height - th
        for y in stride(from: 0, through: maxY, by: step) {
            for x in stride(from: 0, through: maxX, by: step) {
                var sum: Float = 0, sumSq: Float = 0, dot: Float = 0
                for ty in 0..<th {
                    let row = (y + ty) * src.width + x
                    let tRow = ty * tw
                    for tx in 0..<tw {
                        let sv = Float(src.pixels[row + tx])
                        let tv = Float(tpl.pixels[tRow + tx])
                        sum += sv; sumSq += sv * sv; dot += sv * tv
                    }
                }
                let count = Float(tw * th)
                let mean = sum / count
                let variance = max(1e-4, sumSq - count * mean * mean)
                let score = (dot - sum * tplMean) / (sqrt(variance) * tplNorm)
                if score > best { best = score; bestX = x; bestY = y }
            }
        }
        guard bestX >= 0 else { return nil }
        return (best, bestX, bestY)
    }
}
