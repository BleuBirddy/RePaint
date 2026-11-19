import Foundation
import simd

/// One of the printer's three directions. X runs left to right across the
/// bed, Y front to back, Z straight up.
nonisolated enum Axis: String, Sendable, CaseIterable {
    case x = "X", y = "Y", z = "Z"

    var vector: SIMD3<Float> {
        switch self {
        case .x: [1, 0, 0]
        case .y: [0, 1, 0]
        case .z: [0, 0, 1]
        }
    }
}

/// How the model is turned, sized and placed on the bed, relative to the
/// pose it has in its file.
///
/// The file's own position is ignored (CAD programs leave parts anywhere).
/// Instead the model is turned and scaled first, and then the box around the
/// result is put where `offset` and `lift` say. Placing by the box means a
/// model stays sitting on the bed while it is being turned, with no need to
/// drop it again after every rotation.
nonisolated struct ModelTransform: Sendable, Equatable {
    /// Stored as a quaternion, not three angles: turns about the bed's axes
    /// then simply stack up in the order the user makes them, and Lay flat
    /// can set any direction without the angles fighting each other.
    var rotation = simd_quatf(ix: 0, iy: 0, iz: 0, r: 1)
    /// The same in every direction; 1 is the file's size.
    var scale: Float = 1
    /// Where the middle of the model's box is, in mm from the middle of the bed.
    var offset: SIMD2<Float> = .zero
    /// How far the model's lowest point is above the bed. Negative sinks the
    /// model into the bed, and the part below is not printed.
    var lift: Float = 0

    static let identity = ModelTransform()

    static let scaleRange: ClosedRange<Float> = 0.01...100

    /// Turns the model about one of the bed's axes (not the model's own),
    /// on top of whatever turns were made before. Positive is anticlockwise
    /// when looking down the axis towards the origin.
    mutating func rotate(degrees: Float, around axis: Axis) {
        let turn = simd_quatf(angle: degrees * .pi / 180, axis: axis.vector)
        // Normalising each time stops rounding errors from piling up over
        // many turns and slowly stretching the model.
        rotation = simd_normalize(turn * rotation)
    }

    mutating func dropToBed() { lift = 0 }
    mutating func centreOnBed() { offset = .zero }

    /// The turn and scale as a 3 × 3 matrix.
    var linear: simd_float3x3 {
        var m = simd_float3x3(rotation)
        // A quarter turn should give exactly 0 and ±1 here, but comes out as
        // 0.99999994 and 1e-8. Snapping those makes right-angle turns exact,
        // so a 20 mm box still measures 20 and its walls stay truly vertical.
        for c in 0..<3 {
            for r in 0..<3 {
                let v = m[c][r]
                if abs(v) < 1e-6 { m[c][r] = 0 }
                else if abs(abs(v) - 1) < 1e-6 { m[c][r] = v < 0 ? -1 : 1 }
            }
        }
        return m * scale
    }

    /// Where the model ends up: the matrix that takes a point of the file to
    /// its place on the bed, and the box around the placed model.
    struct Placement: Sendable {
        var matrix: simd_float4x4
        var min: SIMD3<Float>
        var max: SIMD3<Float>
        var size: SIMD3<Float> { max - min }
    }

    /// `points` only has to include the model's outermost corners (its convex
    /// hull is enough, and far quicker than every vertex of a big mesh).
    /// nil when there are no points.
    func placement(of points: [SIMD3<Float>], on bed: Bed) -> Placement? {
        guard let first = points.first else { return nil }
        let m = linear
        var lo = m * first
        var hi = lo
        for p in points {
            let q = m * p
            lo = simd_min(lo, q)
            hi = simd_max(hi, q)
        }
        let middle = (lo + hi) / 2
        let shift = SIMD3<Float>(bed.width / 2 + offset.x - middle.x,
                                 bed.depth / 2 + offset.y - middle.y,
                                 lift - lo.z)
        let matrix = simd_float4x4(SIMD4(m.columns.0, 0), SIMD4(m.columns.1, 0),
                                   SIMD4(m.columns.2, 0), SIMD4(shift, 1))
        return Placement(matrix: matrix, min: lo + shift, max: hi + shift)
    }

    /// The mesh as it will be printed. This is what gets sliced.
    func applied(to mesh: Mesh, on bed: Bed) -> Mesh {
        guard let place = placement(of: mesh.vertices, on: bed) else { return mesh }
        let m = linear
        let c = place.matrix.columns.3
        let shift = SIMD3<Float>(c.x, c.y, c.z)
        return Mesh(vertices: mesh.vertices.map { m * $0 + shift })
    }
}

extension Bed {
    /// Whether a placed model is inside the build volume. Unlike
    /// `fits(_:)` this also catches a model that is small enough but has
    /// been moved over the edge.
    func contains(_ place: ModelTransform.Placement) -> Bool {
        // A model exactly as wide as the bed must pass, whatever the last
        // digit of the arithmetic says.
        let slack: Float = 0.001
        return place.min.x >= -slack && place.min.y >= -slack
            && place.max.x <= width + slack && place.max.y <= depth + slack
            && place.max.z <= height + slack
    }

    /// Small enough to fit somewhere on the bed, wherever it is now.
    func fits(size s: SIMD3<Float>) -> Bool {
        s.x <= width && s.y <= depth && s.z <= height
    }
}
