import ArgentCore
import Foundation
import simd

enum RepeatColor {
    static let maximum: Float = 0.05

    /// Joint bounds for one color axis. All linked frames have the same
    /// starting cast, so the sign of a move is fixed by the frame's own gray.
    struct AxisBounds {
        private struct Step {
            let to: Int
            let limit: Float
        }
        private var moves: [Int: Float] = [:]
        private var steps: [Int: [Step]] = [:]

        mutating func include(_ i: Int, _ j: Int, left: Float, right: Float, direct: Float, measured: Float) {
            guard measured * direct > 0, abs(direct) <= maximum else { return }
            let limit = min(abs(measured), abs(direct))
            if left * right <= 0 {
                // Across the shared gray, split the supported difference in
                // proportion to each distance. Respect every pair's share.
                let scale = limit / max(limit, abs(left) + abs(right))
                let a = scale * left, b = scale * right
                if abs(a) < abs(moves[i] ?? .infinity) { moves[i] = a }
                if abs(b) < abs(moves[j] ?? .infinity) { moves[j] = b }
            } else {
                // On the same side, magnitudes must obey near <= far <= near + limit.
                // A frame with no spanning pair or incoming step starts at zero.
                let (near, far) = left * direct > 0 ? (i, j) : (j, i)
                if moves[far] == nil { moves[far] = copysign(maximum, left) }
                steps[near, default: []].append(Step(to: far, limit: limit))
                steps[far, default: []].append(Step(to: near, limit: 0))
            }
        }

        mutating func apply(axis: Int, to changes: inout [Int: SIMD2<Float>]) {
            // Each tighter bound can only reduce a magnitude. Propagate it
            // along the affected steps, including back toward the shared
            // gray when a second path has capped the farther frame.
            var pending = steps.keys.filter { abs(moves[$0] ?? 0) < maximum }
            var head = 0
            while head < pending.count {
                let i = pending[head]
                head += 1
                let amount = abs(moves[i] ?? 0)
                for step in steps[i] ?? [] {
                    let cap = amount + step.limit
                    guard let current = moves[step.to], abs(current) > cap else { continue }
                    moves[step.to] = copysign(cap, current)
                    pending.append(step.to)
                }
            }
            for (i, move) in moves where move != 0 { changes[i, default: .zero][axis] = move }
        }
    }

    static func axes(_ cast: SIMD3<Float>) -> SIMD2<Float> {
        let v = AutoBalance.axes(cast)
        return SIMD2(v.redBlue, v.greenMagenta)
    }

    static func measurements(_ input: SequenceAims.Input, _ a: Frame, _ b: Frame) -> (ExposureAnalysis, ExposureAnalysis)? {
        guard a.info.model == b.info.model, !a.info.model.isEmpty,
              let ia = a.info.iso, let ib = b.info.iso, min(ia, ib) > 0, min(ia, ib) <= max(ia, ib) / 2,
              let ma = input.analyses[a.url], let mb = input.analyses[b.url],
              let t = ma.asShotTemperature, t > 0, t.isFinite, t == mb.asShotTemperature,
              ma.faces.isEmpty, mb.faces.isEmpty,
              ma.grayEstimate.count == 3, mb.grayEstimate.count == 3,
              ma.grayEstimate.allSatisfy(\.isFinite), mb.grayEstimate.allSatisfy(\.isFinite) else { return nil }
        return (ma, mb)
    }

    /// A nonuniform color shift can end the verified links one frame before the
    /// roll's shared gray ends. Correcting only the linked side can then reverse
    /// the observed shift. Undo smoothing of that axis on the isolated endpoint
    /// only if every region supports its own estimate. It receives no other
    /// frame's color, no link and no change to exposure or tone.
    static func keepIndependentGray(_ input: SequenceAims.Input, links: [SequenceAims.Link],
                                    changes: [Int: SIMD2<Float>], maximum: Float, aims: inout [URL: PrintAim]) {
        let frames = input.frames
        guard !changes.isEmpty, changes.count < frames.count else { return }
        var linked = [Bool](repeating: false, count: frames.count)
        for link in links { linked[link.earlier] = true; linked[link.later] = true }
        for (i, change) in changes {
            for direction in [-1, 1] {
                let j = i + direction, next = j + direction
                guard frames.indices.contains(j), !linked[j] else { continue }
                let a = frames[i], b = frames[j]
                guard let (ma, mb) = measurements(input, a, b),
                      let ia = a.info.iso, let ib = b.info.iso, ib > ia,
                      let ea = a.info.sceneEV100, let eb = b.info.sceneEV100, abs(ea - eb) <= 1.0 / 6,
                      a.info.flashFired == false, b.info.flashFired == false,
                      !SequenceEvidence.captureBoundary(a, b, confirmed: input.confirmedBracketMembers),
                      !RollSmoothing.splits(a, b, analyses: input.analyses),
                      !frames.indices.contains(next) || RollSmoothing.splits(b, frames[next], analyses: input.analyses),
                      input.frameStocks[a.url] == nil, input.frameStocks[b.url] == nil,
                      input.frameControls[a.url] == input.frameControls[b.url],
                      let left = aims[a.url], var right = aims[b.url],
                      left.cast == right.cast, left.indoorBalance == right.indoorBalance,
                      let da = input.descriptors[a.url], let db = input.descriptors[b.url] else { continue }

                // A step past the corrected neighbour must agree with both
                // independent grays. A single region can veto either axis.
                let center = axes(right.cast), own = axes(AutoBalance.cast(mb))
                let measured = own - axes(AutoBalance.cast(ma))
                var target = center
                for k in 0..<2 {
                    let move = own[k] - center[k], step = move - change[k]
                    guard change[k] * step > 0, measured[k] * step > 0,
                          abs(move) <= maximum, abs(measured[k]) <= maximum,
                          supports(da, db, exposure: Float(ea - eb), axis: k, step: step) else { continue }
                    target[k] = own[k]
                }
                if target != center {
                    right.cast = AutoBalance.cast(redBlue: target.x, greenMagenta: target.y)
                    aims[b.url] = right
                }
            }
        }
    }

    /// For a measured difference d, |d − step| < |d| iff d passes step/2
    /// in the proposed direction. Compare channel products against that one
    /// precomputed ratio. Green–magenta uses G²/(RB), doubling the log shift.
    private static func supports(_ a: SequenceDescriptor, _ b: SequenceDescriptor, exposure: Float,
                                 axis: Int, step: Float) -> Bool {
        let w = a.width, h = a.height
        guard (8...SequenceDescriptor.longSide).contains(w), (8...SequenceDescriptor.longSide).contains(h),
              w == b.width, h == b.height, a.rgb.count == w * h * 3, b.rgb.count == a.rgb.count,
              a.unclipped.count == w * h, b.unclipped.count == a.unclipped.count else { return false }
        let ratio = exp2(axis == 0 ? step / 2 : step)
        let lo = exp2(exposure - 1.0 / 3), hi = exp2(exposure + 1.0 / 3)
        var sums = (n: 0.0, x: 0.0, y: 0.0, xx: 0.0, yy: 0.0, xy: 0.0)
        for row in 0..<4 {
            let rows = (row * h / 4)..<((row + 1) * h / 4)
            for col in 0..<4 {
                let cols = (col * w / 4)..<((col + 1) * w / 4)
                var aligned = 0, closer = 0
                for y in rows {
                    for x in cols {
                        let i = y * w + x, k = 3 * i
                        guard a.unclipped[i] >= 0.9, b.unclipped[i] >= 0.9 else { continue }
                        let p = SIMD3(a.rgb[k], a.rgb[k + 1], a.rgb[k + 2])
                        let q = SIMD3(b.rgb[k], b.rgb[k + 1], b.rgb[k + 2])
                        guard p.min() > 0, q.min() > 0 else { continue }
                        let u = simd_dot(p, Rec2020.luma), v = simd_dot(q, Rec2020.luma)
                        SequenceEvidence.add(Double(u), Double(v), to: &sums)
                        guard v >= lo * u, v <= hi * u else { continue }
                        aligned += 1
                        let lhs = axis == 0 ? q.x * p.z : (q.y * q.y) * (p.x * p.z)
                        let rhs = axis == 0 ? p.x * q.z : (p.y * p.y) * (q.x * q.z)
                        if step > 0 ? lhs > ratio * rhs : lhs < ratio * rhs { closer += 1 }
                    }
                }
                let count = rows.count * cols.count
                // Keep the 80% lightness gate used in measuredShift. Count
                // missing cells against the color majority in each region.
                guard aligned * 5 >= count * 4, closer * 2 > count else { return false }
            }
        }
        // Require at least 10% RMS contrast on both sides of the correlation.
        return sums.n * sums.xx > 1.01 * sums.x * sums.x && sums.n * sums.yy > 1.01 * sums.y * sums.y
            && SequenceEvidence.correlation(sums) >= 0.99
    }
}
