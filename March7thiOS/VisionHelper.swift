import Foundation
import UIKit
import Vision

/// 画面识别：Apple Vision OCR + 灰度归一化互相关模板匹配。
/// 返回坐标均为归一化 (0..1, 左上角原点)，与 crop 参数口径一致。
enum VisionHelper {

    struct OCRHit {
        let text: String
        /// 归一化中心点（左上原点）
        let center: CGPoint
        let confidence: Float
    }

    /// 用 Vision 识别简体中文/英文，返回每条文字及其归一化中心点。
    static func recognizeText(in image: UIImage) async -> [OCRHit] {
        guard let cgImage = image.cgImage else { return [] }
        return await withCheckedContinuation { continuation in
            let request = VNRecognizeTextRequest { request, _ in
                guard let observations = request.results as? [VNRecognizedTextObservation] else {
                    continuation.resume(returning: [])
                    return
                }
                let hits: [OCRHit] = observations.compactMap { obs in
                    guard let candidate = obs.topCandidates(1).first else { return nil }
                    let box = obs.boundingBox // Vision 原点在左下角
                    let cx = box.midX
                    let cy = 1.0 - box.midY
                    return OCRHit(text: candidate.string,
                                  center: CGPoint(x: cx, y: cy),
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

    /// 在画面中查找文字，返回匹配项的归一化中心点（优先置信度最高）。
    static func findText(_ target: String, in image: UIImage,
                         contains: Bool = true) async -> CGPoint? {
        let hits = await recognizeText(in: image)
        let needle = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let matched = hits.filter { hit in
            contains ? hit.text.contains(needle) : hit.text == needle
        }.sorted { $0.confidence > $1.confidence }
        return matched.first?.center
    }

    /// 灰度模板匹配（归一化互相关），返回模板左上角在画面中的归一化坐标。
    static func findTemplate(_ template: UIImage, in image: UIImage,
                             threshold: Float = 0.85,
                             step: Int = 2) -> CGRect? {
        guard let src = grayBuffer(image), let tpl = grayBuffer(template) else { return nil }
        let tw = tpl.width, th = tpl.height
        guard tw > 0, th > 0, src.width >= tw, src.height >= th else { return nil }

        var tplMean: Float = 0
        for v in tpl.pixels { tplMean += Float(v) }
        tplMean /= Float(tpl.pixels.count)

        var tplNorm: Float = 0
        for v in tpl.pixels {
            let d = Float(v) - tplMean
            tplNorm += d * d
        }
        tplNorm = sqrt(tplNorm)
        guard tplNorm > 1e-4 else { return nil }

        var best: Float = threshold
        var bestX = -1, bestY = -1
        let maxX = src.width - tw
        let maxY = src.height - th

        for y in stride(from: 0, through: maxY, by: step) {
            for x in stride(from: 0, through: maxX, by: step) {
                var sum: Float = 0
                var sumSq: Float = 0
                var dot: Float = 0
                var count: Float = 0
                for ty in 0..<th {
                    let row = (y + ty) * src.width + x
                    let tRow = ty * tw
                    for tx in 0..<tw {
                        let sv = Float(src.pixels[row + tx])
                        let tv = Float(tpl.pixels[tRow + tx])
                        sum += sv
                        sumSq += sv * sv
                        dot += sv * tv
                        count += 1
                    }
                }
                let mean = sum / count
                let variance = max(1e-4, sumSq - count * mean * mean)
                let score = (dot - sum * tplMean) / (sqrt(variance) * tplNorm)
                if score > best {
                    best = score
                    bestX = x
                    bestY = y
                }
            }
        }
        guard bestX >= 0 else { return nil }
        return CGRect(x: Double(bestX) / Double(src.width),
                      y: Double(bestY) / Double(src.height),
                      width: Double(tw) / Double(src.width),
                      height: Double(th) / Double(src.height))
    }

    private struct GrayBuffer {
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    private static func grayBuffer(_ image: UIImage) -> GrayBuffer? {
        guard let cg = image.cgImage else { return nil }
        let w = cg.width, h = cg.height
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
}
