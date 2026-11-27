import Foundation
import simd

/// Picks which way up to print a model ("Lay flat").
///
/// It tries a set of directions as "down" and works out, for each, how much
/// flat surface would rest on the bed and how much support the overhangs
/// would need. Poses that sit on a real flat side of the model (see
/// `Resting.sitsFlat`) are preferred; a model with no flat side to sit on
/// (a shell, a pebble) is laid about as low as it will go. Within either
/// group the pose needing the least support wins.
///
/// What it does not know about: the strength of the finished part along its
/// layers, how supports would scar a visible face, or whether the result
/// fits the bed. It is a starting point to adjust by hand, not a verdict.
nonisolated enum AutoOrient {
    /// What one orientation would mean for the print, in mm² and mm.
    struct Resting: Sendable, Equatable {
        /// Flat surface touching the bed.
        var contactArea: Float
        /// Downward-facing surface flatter than the support angle, not
        /// counting what rests on the bed.
        var overhangArea: Float
        var height: Float

        /// True when the flat contact is big enough to hold the print: the
        /// pose is no more than eight times taller than its contact patch is
        /// wide. Eight is lenient on purpose. An 80 mm candle on a 20 mm
        /// foot prints fine and must be left standing; a shell leaning on a
        /// few mm² must not count as "flat".
        var sitsFlat: Bool { height <= 8 * contactArea.squareRoot() }

        /// Roughly how much space the supports would fill, in mm³: every
        /// overhanging patch times its height above the bed. Area alone
        /// would call a wide, low overhang (short, cheap supports) worse
        /// than a small one high up.
        var supportVolume: Float
    }

    struct Choice: Sendable, Equatable {
        /// The model's new rotation (a whole `ModelTransform.rotation`, not a
        /// turn to add).
        var rotation: simd_quatf
        var before: Resting
        var after: Resting
        /// False when the model was already the best way up.
        var changed: Bool
    }

    /// - Parameters:
    ///   - mesh: the model as it is in its file.
    ///   - hull: its convex hull, or nil if that couldn't be built; then
    ///     only the six axis directions are tried.
    ///   - current: the rotation the model has now.
    ///   - scale: only used to report areas in real mm².
    ///   - overhangAngle: the support angle from the slice settings, in
    ///     degrees up from the bed.
    static func choose(mesh: Mesh, hull: ConvexHull?, current: simd_quatf,
                       scale: Float = 1, overhangAngle: Double = 45) -> Choice? {
        guard mesh.triangleCount > 0 else { return nil }
        let surface = Surface(mesh: mesh, outline: hull?.points ?? mesh.vertices,
                              scale: scale, overhangAngle: overhangAngle)

        // The direction (in the file's coordinates) that points at the bed now.
        let nowDown = simd_act(current.inverse, SIMD3<Float>(0, 0, -1))
        // "Now" goes first: on a tie the model is left alone.
        var candidates = [nowDown]
        // A model rests on a face of its hull, so the hull's biggest flat
        // sides are the candidates. Plus the file's six axis directions,
        // which are what the designer drew it along.
        if let hull { candidates += flatSides(of: hull, limit: 40) }
        candidates += [[0, 0, -1], [0, 0, 1], [0, -1, 0], [0, 1, 0], [-1, 0, 0], [1, 0, 0]]
        // And the directions the model itself is longest and thinnest
        // along, for a rounded shape saved at an odd angle: its lowest pose
        // has its thinnest direction pointing up.
        for axis in surface.principalAxes() { candidates += [axis, -axis] }

        // "Now" is first in the list, so `turn` is 0 for it.
        var poses = candidates.map { down in
            (down: down, resting: surface.resting(down: down),
             // How far the model would have to turn to get there.
             turn: acos(min(max(simd_dot(down, nowDown), -1), 1)))
        }
        let before = poses[0].resting

        if poses.contains(where: \.resting.sitsFlat) {
            poses.removeAll { !$0.resting.sitsFlat }
        } else {
            // Nothing flat to sit on. Least support alone would lean the
            // model at some tall, odd angle that happens to hide its
            // overhangs, so only poses within a quarter of the lowest are
            // in the running.
            let lowest = poses.map(\.resting.height).min()!
            poses.removeAll { $0.resting.height > lowest * 1.25 }
        }

        // Differences smaller than these are tessellation noise, not a
        // reason to prefer one pose. Without them a round model ends up
        // leaning by a degree or two on whichever facet came out a hair
        // "better", and a model that is fine gets moved for nothing.
        let heightNoise = surface.extent * 0.01
        let areaNoise = surface.totalArea * 1e-4
        var best = poses[0]
        for pose in poses.dropFirst() {
            let r = pose.resting, b = best.resting
            let better: Bool
            // Support within a twentieth of each other counts as equal.
            // (Measured against the poses themselves, so "none at all"
            // still beats "a little".)
            let volumeNoise = 0.05 * max(r.supportVolume, b.supportVolume) + 1e-6 * surface.totalArea * surface.extent
            if abs(r.supportVolume - b.supportVolume) > volumeNoise {
                better = r.supportVolume < b.supportVolume
            } else if abs(r.height - b.height) > heightNoise {
                // Lower is quicker to print and harder to knock over.
                better = r.height < b.height
            } else if abs(r.contactArea - b.contactArea) > areaNoise {
                better = r.contactArea > b.contactArea
            } else {
                // All else equal, disturb the model least. ("Now" has turn
                // 0, so an already good pose is left alone.)
                better = pose.turn < best.turn - 1e-3
            }
            if better { best = pose }
        }

        guard best.turn > 1e-3 else {
            return Choice(rotation: current, before: before, after: before, changed: false)
        }
        // Tip the model, as it stands now, by the shortest turn that brings
        // the chosen side down. That keeps the way it faces around Z as much
        // as possible.
        let pointing = simd_act(current, best.down)
        let tip = shortestTurn(from: pointing, to: [0, 0, -1])
        return Choice(rotation: simd_normalize(tip * current), before: before, after: best.resting, changed: true)
    }

    /// The outward directions of the hull's largest flat sides, biggest first.
    static func flatSides(of hull: ConvexHull, limit: Int) -> [SIMD3<Float>] {
        // A flat side is several triangles with (almost) the same normal.
        // Rounding the normal to a coarse grid groups them. A side whose
        // normal falls on a grid line can be split in two; then it merely
        // ranks a little lower in this list, the real scoring comes later.
        var groups = [SIMD3<Int32>: (sum: SIMD3<Float>, area: Float)]()
        for f in hull.faces where f.area > 0 {
            let cell = SIMD3<Int32>((f.normal * 40).rounded(.toNearestOrAwayFromZero))
            var g = groups[cell] ?? (.zero, 0)
            g.sum += f.normal * f.area
            g.area += f.area
            groups[cell] = g
        }
        return groups.values
            .sorted { $0.area > $1.area }
            .prefix(limit)
            .compactMap { simd_length($0.sum) > 0 ? simd_normalize($0.sum) : nil }
    }

    static func shortestTurn(from a: SIMD3<Float>, to b: SIMD3<Float>) -> simd_quatf {
        // Exactly opposite directions have no single shortest turn (any
        // half turn does), and the general formula divides by zero there.
        if simd_dot(a, b) < -0.99999 {
            let side: SIMD3<Float> = abs(a.x) < 0.9 ? [1, 0, 0] : [0, 1, 0]
            return simd_quatf(angle: .pi, axis: simd_normalize(simd_cross(a, side)))
        }
        return simd_quatf(from: a, to: b)
    }

    /// The mesh's triangles with their normals and areas worked out once, so
    /// trying forty orientations doesn't redo that forty times.
    private struct Surface {
        let vertices: [SIMD3<Float>]
        let outline: [SIMD3<Float>]
        var normals: [SIMD3<Float>]
        var areas: [Float]
        var totalArea: Float = 0
        var extent: Float
        let scale: Float
        let cosOverhang: Float

        init(mesh: Mesh, outline: [SIMD3<Float>], scale: Float, overhangAngle: Double) {
            vertices = mesh.vertices
            self.outline = outline
            self.scale = scale
            cosOverhang = Float(cos(min(max(overhangAngle, 1), 80) * .pi / 180))
            extent = simd_reduce_max(mesh.size) * scale
            normals = []
            areas = []
            normals.reserveCapacity(mesh.triangleCount)
            areas.reserveCapacity(mesh.triangleCount)
            for t in stride(from: 0, to: vertices.count, by: 3) {
                let cross = simd_cross(vertices[t + 1] - vertices[t], vertices[t + 2] - vertices[t])
                let length = simd_length(cross)
                normals.append(length > 0 ? cross / length : .zero)
                let area = length / 2 * scale * scale
                areas.append(area)
                totalArea += area
            }
        }

        func resting(down: SIMD3<Float>) -> Resting {
            // Height above the bed is measured against the lowest point,
            // which is always a hull corner.
            var floor = Float.infinity, ceiling = -Float.infinity
            for p in outline {
                let h = -simd_dot(down, p)
                floor = min(floor, h)
                ceiling = max(ceiling, h)
            }
            // A triangle rests on the bed when it faces straight down
            // (within a few degrees) and lies in the lowest 0.05 mm, a
            // fraction of a first layer.
            let cosFlat: Float = 0.99
            let touching = 0.05 / scale

            var contact: Float = 0, overhang: Float = 0, volume: Float = 0
            for t in normals.indices {
                let facing = simd_dot(normals[t], down)
                guard facing > cosOverhang else { continue }
                let top = max(-simd_dot(down, vertices[t * 3]),
                              -simd_dot(down, vertices[t * 3 + 1]),
                              -simd_dot(down, vertices[t * 3 + 2])) - floor
                if facing > cosFlat, top < touching {
                    contact += areas[t]
                } else {
                    overhang += areas[t]
                    let middle = -simd_dot(down, cornerSum(t)) / 3
                    // `facing` turns the patch's area into its shadow on
                    // the bed, which is what a column of support stands on.
                    volume += areas[t] * facing * (middle - floor) * scale
                }
            }
            return Resting(contactArea: contact, overhangArea: overhang,
                           height: (ceiling - floor) * scale, supportVolume: volume)
        }

        /// The three directions the surface is spread along, found the
        /// usual way (the eigenvectors of how the surface's points vary
        /// around their middle, "principal component analysis").
        func principalAxes() -> [SIMD3<Float>] {
            var middle = SIMD3<Double>.zero, weight = 0.0
            for t in areas.indices {
                let c = SIMD3<Double>(cornerSum(t)) / 3
                middle += Double(areas[t]) * c
                weight += Double(areas[t])
            }
            guard weight > 0 else { return [] }
            middle /= weight
            var spread = simd_double3x3(0)
            for t in areas.indices {
                let d = SIMD3<Double>(cornerSum(t)) / 3 - middle
                let a = Double(areas[t])
                spread += simd_double3x3(columns: (a * d.x * d, a * d.y * d, a * d.z * d))
            }
            // Jacobi's method: keep turning the matrix in the plane of its
            // biggest off-diagonal pair until only the diagonal is left; the
            // turns, multiplied together, are the axes. A 3 × 3 settles in a
            // few rounds.
            var axes = matrix_identity_double3x3
            for _ in 0..<30 {
                for (p, q) in [(0, 1), (0, 2), (1, 2)] where abs(spread[q][p]) > 1e-12 * weight {
                    let angle = 0.5 * atan2(2 * spread[q][p], spread[q][q] - spread[p][p])
                    var turn = matrix_identity_double3x3
                    turn[p][p] = cos(angle)
                    turn[q][q] = cos(angle)
                    turn[q][p] = sin(angle)
                    turn[p][q] = -sin(angle)
                    spread = turn.transpose * spread * turn
                    axes = axes * turn
                }
            }
            return [axes.columns.0, axes.columns.1, axes.columns.2].map { SIMD3<Float>(simd_normalize($0)) }
        }

        /// Triangle `t`'s three corners added together (three times its middle).
        private func cornerSum(_ t: Int) -> SIMD3<Float> {
            vertices[t * 3] + vertices[t * 3 + 1] + vertices[t * 3 + 2]
        }
    }
}
