import Foundation
import simd

/// The convex hull of a model: the shape a tight elastic skin stretched
/// around it would take.
///
/// Two things need it. A model set down on a table always comes to rest on
/// one of its hull's faces, so those faces are the candidates for Lay flat.
/// And the box around a turned model depends only on the hull's corners, a
/// few hundred points instead of every vertex, which keeps the size readout
/// instant while a 100,000-triangle model is being turned.
nonisolated struct ConvexHull: Sendable {
    struct Face: Sendable {
        /// Unit length, pointing out of the model.
        var normal: SIMD3<Float>
        /// Every point of the model satisfies `dot(normal, p) <= offset`.
        var offset: Float
        var area: Float
    }

    /// The hull's corners only.
    let points: [SIMD3<Float>]
    /// All triangles, so a flat side of the model is usually several faces
    /// sharing one normal.
    let faces: [Face]

    /// nil when the points have no volume (fewer than four, or all in one
    /// plane), or if no attempt produced a closed hull. Callers fall back to
    /// using every vertex.
    init?(of input: [SIMD3<Float>]) {
        // Doubles, because deciding whether a point lies just outside a face
        // is exactly the kind of sum where Float's seven digits run out.
        var p = input.map { SIMD3<Double>($0) }
        guard let first = Self.build(p) else { return nil }
        var built = first.hull
        // Real models are full of points that lie exactly on one plane or
        // one cylinder, and there rounding can make the method contradict
        // itself and leave a hole. The standard cure (Qhull calls it
        // "joggle") is to nudge every point by a random hair's breadth so no
        // four are exactly coplanar, and try again, a little harder each
        // time. The corners found are then reported at their true positions.
        var nudge = first.extent * 1e-7
        var random = SplitMix(seed: 0x5EED)
        while built == nil, nudge < first.extent * 1e-3 {
            p = input.map { SIMD3<Double>($0) + nudge * random.vector() }
            built = Self.build(p)?.hull
            nudge *= 10
        }
        guard let built else { return nil }
        points = built.corners.map { input[$0] }
        faces = built.faces
    }

    /// A tiny repeatable random source: the same file must give the same
    /// hull every time it is opened.
    private struct SplitMix {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        /// Each part between -1 and 1.
        mutating func vector() -> SIMD3<Double> {
            func unit() -> Double { Double(next() >> 11) / Double(1 << 53) * 2 - 1 }
            return [unit(), unit(), unit()]
        }
    }

    /// One run of Quickhull: start with a tetrahedron, then again and again
    /// take the point furthest outside some face, remove every face that
    /// point can "see", and stitch the point to the rim of the hole.
    ///
    /// Returns nil for points with no volume. Otherwise the size of the
    /// point cloud, and the hull (corner indices and faces) unless the run
    /// went wrong and left a hole.
    private static func build(_ p: [SIMD3<Double>])
        -> (extent: Double, hull: (corners: [Int], faces: [Face])?)? {
        typealias V = SIMD3<Double>
        guard p.count >= 4 else { return nil }

        // The six points furthest out along the axes; the two furthest apart
        // of those make a long first edge.
        var extremes = [Int](repeating: 0, count: 6)
        for (i, v) in p.enumerated() {
            for a in 0..<3 {
                if v[a] < p[extremes[a * 2]][a] { extremes[a * 2] = i }
                if v[a] > p[extremes[a * 2 + 1]][a] { extremes[a * 2 + 1] = i }
            }
        }
        var i0 = 0, i1 = 0, longest = 0.0
        for a in extremes {
            for b in extremes where simd_distance_squared(p[a], p[b]) > longest {
                longest = simd_distance_squared(p[a], p[b])
                (i0, i1) = (a, b)
            }
        }
        guard longest > 0 else { return nil }
        let extent = longest.squareRoot()
        // A point closer to the hull than this isn't worth a corner of its
        // own: a ten-thousandth of a millimetre on a 100 mm model. STL
        // coordinates are Floats, so flat sides are only about this flat.
        let eps = extent * 1e-6

        let line = simd_normalize(p[i1] - p[i0])
        var i2 = 0, furthest = 0.0
        for (i, v) in p.enumerated() {
            let d = simd_length_squared(simd_cross(line, v - p[i0]))
            if d > furthest { (furthest, i2) = (d, i) }
        }
        guard furthest.squareRoot() > eps else { return nil }

        let base = simd_normalize(simd_cross(p[i1] - p[i0], p[i2] - p[i0]))
        var i3 = 0
        furthest = 0
        for (i, v) in p.enumerated() {
            let d = abs(simd_dot(base, v - p[i0]))
            if d > furthest { (furthest, i3) = (d, i) }
        }
        guard furthest > eps else { return nil }

        struct Build {
            var a: Int, b: Int, c: Int
            var normal: V
            var offset: Double
            var area: Double
            /// Points not yet in the hull that lie outside this face.
            var outside: [Int] = []
            var alive = true
        }
        var faces = [Build]()
        // Which face owns each directed edge a→b. The face on the other
        // side of that edge owns b→a.
        var owner = [UInt64: Int]()
        func key(_ a: Int, _ b: Int) -> UInt64 { UInt64(a) << 32 | UInt64(b) }

        func add(_ a: Int, _ b: Int, _ c: Int, ifFlat fallback: V) -> Int {
            let cross = simd_cross(p[b] - p[a], p[c] - p[a])
            let length = simd_length(cross)
            // Three points in a line have no facing direction of their own;
            // borrow the neighbour's so the face is harmless.
            let n = length > eps * eps ? cross / length : fallback
            faces.append(Build(a: a, b: b, c: c, normal: n, offset: simd_dot(n, p[a]), area: length / 2))
            let f = faces.count - 1
            owner[key(a, b)] = f
            owner[key(b, c)] = f
            owner[key(c, a)] = f
            return f
        }
        func height(_ point: Int, above f: Int) -> Double {
            simd_dot(faces[f].normal, p[point]) - faces[f].offset
        }

        // The first tetrahedron. Each face is wound so that the fourth
        // corner is behind it.
        let corners = [i0, i1, i2, i3]
        for skip in 0..<4 {
            var t = corners
            let inside = t.remove(at: skip)
            let n = simd_cross(p[t[1]] - p[t[0]], p[t[2]] - p[t[0]])
            if simd_dot(n, p[inside] - p[t[0]]) > 0 { t.swapAt(1, 2) }
            _ = add(t[0], t[1], t[2], ifFlat: base)
        }
        for i in p.indices {
            if let f = (0..<4).first(where: { height(i, above: $0) > eps }) {
                faces[f].outside.append(i)
            }
        }

        var todo = Array(0..<4)
        while let f = todo.popLast() {
            guard faces[f].alive, !faces[f].outside.isEmpty else { continue }
            let eye = faces[f].outside.max { height($0, above: f) < height($1, above: f) }!

            // Spread out from this face to every face the point can see.
            // Where a visible face meets one that isn't, that edge is part
            // of the rim the new faces attach to.
            var visible = [f]
            var seen: Set<Int> = [f]
            var rim = [(a: Int, b: Int, beyond: Int)]()
            var next = 0
            while next < visible.count {
                let v = faces[visible[next]]
                next += 1
                for (a, b) in [(v.a, v.b), (v.b, v.c), (v.c, v.a)] {
                    guard let other = owner[key(b, a)] else { return (extent, nil) }
                    if seen.contains(other) { continue }
                    // Strictly above, with no tolerance: "can see" then
                    // means the same for every face, which is what keeps
                    // the removed patch in one piece with a single rim.
                    if height(eye, above: other) > 0 {
                        seen.insert(other)
                        visible.append(other)
                    } else {
                        rim.append((a, b, other))
                    }
                }
            }

            var orphans = [Int]()
            for v in visible {
                orphans += faces[v].outside.filter { $0 != eye }
                faces[v].outside = []
                faces[v].alive = false
                owner[key(faces[v].a, faces[v].b)] = nil
                owner[key(faces[v].b, faces[v].c)] = nil
                owner[key(faces[v].c, faces[v].a)] = nil
            }
            let fresh = rim.map { add($0.a, $0.b, eye, ifFlat: faces[$0.beyond].normal) }
            for i in orphans {
                if let g = fresh.first(where: { height(i, above: $0) > eps }) {
                    faces[g].outside.append(i)
                }
            }
            todo += fresh
        }

        // Every edge must have a face on both sides, or the hull has a hole
        // and can't be trusted.
        let kept = faces.filter(\.alive)
        for f in kept {
            for (a, b) in [(f.a, f.b), (f.b, f.c), (f.c, f.a)] where owner[key(b, a)] == nil {
                return (extent, nil)
            }
        }

        var used = Set<Int>()
        for f in kept { used.formUnion([f.a, f.b, f.c]) }
        return (extent, (used.sorted(), kept.map {
            Face(normal: SIMD3<Float>($0.normal), offset: Float($0.offset), area: Float($0.area))
        }))
    }
}
