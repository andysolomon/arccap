import Foundation
import CoreGraphics

/// Rasterizes click-highlight rings directly into a captured frame's pixels
/// (0x00RRGGBB, top-left origin) with alpha blending and 1px anti-aliasing.
enum ClickOverlay {
    static let ringColor: (Double, Double, Double) = (255, 214, 10) // amber

    /// Amber ring plus a dark halo, so the highlight reads on light and dark content alike.
    static func drawHighlight(into pixels: inout [UInt32], width: Int, height: Int,
                              center: CGPoint, radius: Double, thickness: Double, alpha: Double) {
        drawRing(into: &pixels, width: width, height: height, center: center,
                 radius: radius, thickness: thickness + 2.0,
                 color: (0, 0, 0), alpha: alpha * 0.45)
        drawRing(into: &pixels, width: width, height: height, center: center,
                 radius: radius, thickness: thickness,
                 color: ringColor, alpha: alpha)
    }

    static func drawRing(into pixels: inout [UInt32], width: Int, height: Int,
                         center: CGPoint, radius: Double, thickness: Double,
                         color: (Double, Double, Double), alpha: Double) {
        guard alpha > 0.004, radius > 0, thickness > 0, width > 0, height > 0 else { return }
        let outer = radius + thickness / 2
        let inner = radius - thickness / 2
        let minX = max(0, Int((center.x - outer - 1).rounded(.down)))
        let maxX = min(width - 1, Int((center.x + outer + 1).rounded(.up)))
        let minY = max(0, Int((center.y - outer - 1).rounded(.down)))
        let maxY = min(height - 1, Int((center.y + outer + 1).rounded(.up)))
        guard minX <= maxX, minY <= maxY else { return }

        pixels.withUnsafeMutableBufferPointer { p in
            for y in minY...maxY {
                let dy = Double(y) + 0.5 - center.y
                let rowBase = y * width
                for x in minX...maxX {
                    let dx = Double(x) + 0.5 - center.x
                    let dist = (dx * dx + dy * dy).squareRoot()
                    // Coverage: full inside the band, feathered over the last pixel.
                    var coverage = min(outer - dist, dist - inner) + 0.5
                    if coverage <= 0 { continue }
                    coverage = min(coverage, 1)

                    let a = coverage * alpha
                    let i = rowBase + x
                    let dst = p[i]
                    let dr = Double((dst >> 16) & 0xFF)
                    let dg = Double((dst >> 8) & 0xFF)
                    let db = Double(dst & 0xFF)
                    let nr = UInt32(max(0, min(255, (dr + (color.0 - dr) * a).rounded())))
                    let ng = UInt32(max(0, min(255, (dg + (color.1 - dg) * a).rounded())))
                    let nb = UInt32(max(0, min(255, (db + (color.2 - db) * a).rounded())))
                    p[i] = (nr << 16) | (ng << 8) | nb
                }
            }
        }
    }
}
