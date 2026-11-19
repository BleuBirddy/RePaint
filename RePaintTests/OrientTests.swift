import XCTest
import simd
@testable import RePaint

/// The same mesh turned by a fixed rotation, as if the file had been saved
/// in that pose.
private func turned(_ mesh: Mesh, _ degrees: Float, around axis: SIMD3<Float>) -> Mesh {
    let q = simd_quatf(angle: degrees * .pi / 180, axis: simd_normalize(axis))
    return Mesh(vertices: mesh.vertices.map { simd_act(q, $0) })
}

final class ModelTransformTests: XCTestCase {
    private let bed = Bed.bambu256
    /// 10 wide, 20 deep, 30 tall, left far from the origin like a CAD export.
    private let box = boxMesh(from: [100, -50, 7], to: [110, -30, 37])

    private func assertEqual(_ a: SIMD3<Float>, _ b: SIMD3<Float>, accuracy: Float = 1e-4,
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_reduce_max(simd_abs(a - b)), accuracy, "\(a) vs \(b)", file: file, line: line)
    }

    /// Before transforms existed a loaded model went through `placedOnBed`.
    /// An untouched transform must give exactly the same mesh, so paintings
    /// and old habits slice as they did.
    func testIdentityMatchesPlacedOnBed() {
        XCTAssertEqual(ModelTransform.identity.applied(to: box, on: bed),
                       box.placedOnBed(centreX: 128, centreY: 128))
    }

    func testQuarterTurnsSwapTheBoxSides() {
        var t = ModelTransform()
        t.rotate(degrees: 90, around: .x)
        // Tipped over backwards: depth and height change places.
        assertEqual(t.applied(to: box, on: bed).size, [10, 30, 20])

        t = ModelTransform()
        t.rotate(degrees: 90, around: .y)
        assertEqual(t.applied(to: box, on: bed).size, [30, 20, 10])

        t = ModelTransform()
        t.rotate(degrees: -90, around: .z)
        assertEqual(t.applied(to: box, on: bed).size, [20, 10, 30])
    }

    /// Quarter turns are snapped to exact numbers; without that this box
    /// would measure 19.999998 and its walls would lean by a hair.
    func testQuarterTurnIsExact() {
        var t = ModelTransform()
        t.rotate(degrees: 90, around: .x)
        t.rotate(degrees: 90, around: .z)
        XCTAssertEqual(t.applied(to: box, on: bed).size, [30, 10, 20])
    }

    /// Turns are about the bed's axes and stack in the order they are made.
    func testTurnsStackInOrder() {
        var t = ModelTransform()
        t.rotate(degrees: 90, around: .x) // size 10, 30, 20
        t.rotate(degrees: 90, around: .z) // then spun on the bed: 30, 10, 20
        assertEqual(t.applied(to: box, on: bed).size, [30, 10, 20])
    }

    func testTurnedModelStaysOnTheBedAndCentred() {
        var t = ModelTransform()
        t.rotate(degrees: 33, around: .x)
        t.rotate(degrees: -71, around: .y)
        let b = t.applied(to: box, on: bed).bounds!
        XCTAssertEqual(b.min.z, 0, accuracy: 1e-4)
        XCTAssertEqual((b.min.x + b.max.x) / 2, 128, accuracy: 1e-3)
        XCTAssertEqual((b.min.y + b.max.y) / 2, 128, accuracy: 1e-3)
    }

    func testLiftAndDropToBed() {
        var t = ModelTransform()
        t.rotate(degrees: 20, around: .y)
        t.lift = 12.5
        XCTAssertEqual(t.applied(to: box, on: bed).bounds!.min.z, 12.5, accuracy: 1e-4)
        t.dropToBed()
        XCTAssertEqual(t.applied(to: box, on: bed).bounds!.min.z, 0, accuracy: 1e-4)
    }

    func testMoveAndCentre() {
        var t = ModelTransform()
        t.offset = [-40, 25]
        var b = t.applied(to: box, on: bed).bounds!
        assertEqual(b.min, [83, 143, 0])
        t.centreOnBed()
        b = t.applied(to: box, on: bed).bounds!
        assertEqual(b.min, [123, 118, 0])
    }

    func testScale() {
        var t = ModelTransform()
        t.scale = 2.5
        let placed = t.applied(to: box, on: bed)
        assertEqual(placed.size, [25, 50, 75])
        XCTAssertEqual(placed.bounds!.min.z, 0, accuracy: 1e-4)
    }

    /// The screen reads the size from `placement`, fed only the hull's
    /// corners. It must agree with the mesh that actually gets sliced.
    func testPlacementAgreesWithTheAppliedMesh() throws {
        var t = ModelTransform()
        t.rotate(degrees: 40, around: .x)
        t.rotate(degrees: 15, around: .z)
        t.scale = 0.7
        t.offset = [10, -20]
        t.lift = 3
        let hull = try XCTUnwrap(ConvexHull(of: box.vertices))
        let place = try XCTUnwrap(t.placement(of: hull.points, on: bed))
        let b = t.applied(to: box, on: bed).bounds!
        assertEqual(place.min, b.min)
        assertEqual(place.max, b.max)
        // And the matrix, which the 3D view uses, lands a corner in the same spot.
        let p = place.matrix * SIMD4<Float>(box.vertices[0], 1)
        assertEqual([p.x, p.y, p.z], t.applied(to: box, on: bed).vertices[0])
    }

    func testBedContains() throws {
        var t = ModelTransform()
        XCTAssertTrue(bed.contains(try XCTUnwrap(t.placement(of: box.vertices, on: bed))))
        // Small enough, but pushed over the right-hand edge.
        t.offset = [125, 0]
        XCTAssertFalse(bed.contains(try XCTUnwrap(t.placement(of: box.vertices, on: bed))))
        // A model exactly as wide as the bed still fits.
        let full = boxMesh(from: [0, 0, 0], to: [256, 256, 10])
        XCTAssertTrue(bed.contains(try XCTUnwrap(ModelTransform().placement(of: full.vertices, on: bed))))
        // Lifted until the top pokes out of the build volume.
        t = ModelTransform()
        t.lift = 230
        XCTAssertFalse(bed.contains(try XCTUnwrap(t.placement(of: box.vertices, on: bed))))
    }

    /// The point of all this: the slicer sees the turned model.
    func testSlicingFollowsTheTransform() {
        let s = SliceSettings()
        var t = ModelTransform()
        XCTAssertEqual(Slicer.slice(mesh: t.applied(to: box, on: bed), settings: s).layers.count, 150)
        t.rotate(degrees: 90, around: .y) // now 10 mm tall
        let lying = Slicer.slice(mesh: t.applied(to: box, on: bed), settings: s)
        XCTAssertEqual(lying.layers.count, 50)
        XCTAssertEqual(lying.layersWithGaps, 0)
        // Sunk 4 mm into the bed: only the 6 mm above it is printed.
        t.lift = -4
        XCTAssertEqual(Slicer.slice(mesh: t.applied(to: box, on: bed), settings: s).layers.count, 30)
    }
}

final class ConvexHullTests: XCTestCase {
    func testCubeHull() throws {
        var points = boxMesh(from: [0, 0, 0], to: [10, 10, 10]).vertices
        // Points inside and on the faces must not become corners.
        points += [[5, 5, 5], [1, 2, 3], [5, 5, 10], [0, 5, 5], [5, 0, 0]]
        let hull = try XCTUnwrap(ConvexHull(of: points))
        XCTAssertEqual(hull.points.count, 8)
        XCTAssertEqual(hull.faces.map(\.area).reduce(0, +), 600, accuracy: 1e-3)
    }

    func testRandomCloudIsInsideItsHull() throws {
        var rng = SystemRandomNumberGenerator()
        var points = [SIMD3<Float>]()
        for _ in 0..<3000 {
            points.append([Float.random(in: -30...30, using: &rng),
                           Float.random(in: -5...5, using: &rng),
                           Float.random(in: 0...80, using: &rng)])
        }
        // Many points exactly on one plane and on a sphere, the awkward cases.
        for i in 0..<500 {
            let a = Float(i) * 0.37, b = Float(i) * 0.11
            points.append([40 * cos(a), 40 * sin(a), -10])
            points.append([100 + 20 * cos(a) * cos(b), 20 * sin(a) * cos(b), 20 * sin(b)])
        }
        let hull = try XCTUnwrap(ConvexHull(of: points))
        for f in hull.faces {
            for p in points {
                XCTAssertLessThanOrEqual(simd_dot(f.normal, p) - f.offset, 1e-3)
            }
        }
    }

    /// Thousands of points exactly on shared planes and one cylinder: the
    /// case where rounding makes Quickhull trip over itself, and the reason
    /// for the "joggle" retry. (A real 130,000-triangle model with hinge
    /// barrels failed here before that was added.)
    func testManyCoplanarAndCylinderPointsStillGiveAHull() throws {
        var points = [SIMD3<Float>]()
        for i in 0..<720 {
            let a = Float(i) / 720 * 2 * .pi
            for z in stride(from: Float(0), through: 30, by: 2.5) {
                points.append([3.5 * cos(a) + 41.3, 3.5 * sin(a) - 17.7, z])
            }
        }
        for x in stride(from: Float(-20), through: 60, by: 0.7) {
            for y in stride(from: Float(-40), through: 10, by: 0.7) {
                points.append([x, y, 0])
                points.append([x, y, 30])
            }
        }
        let hull = try XCTUnwrap(ConvexHull(of: points))
        let box = Mesh(vertices: hull.points).size
        XCTAssertEqual(box.x, 79.8, accuracy: 0.01)
        XCTAssertEqual(box.z, 30, accuracy: 0.01)
        for f in hull.faces {
            for p in points where simd_dot(f.normal, p) - f.offset > 1e-2 {
                return XCTFail("point outside the hull")
            }
        }
    }

    func testFlatPointsHaveNoHull() {
        let flat: [SIMD3<Float>] = [[0, 0, 0], [1, 0, 0], [0, 1, 0], [1, 1, 0], [0.3, 0.4, 0]]
        XCTAssertNil(ConvexHull(of: flat))
        XCTAssertNil(ConvexHull(of: []))
    }
}

final class AutoOrientTests: XCTestCase {
    private let bed = Bed.bambu256

    /// Runs Lay flat on a mesh and returns it as it would then be sliced.
    private func laidFlat(_ mesh: Mesh, file: StaticString = #filePath, line: UInt = #line) throws -> (Mesh, AutoOrient.Choice) {
        let choice = try XCTUnwrap(AutoOrient.choose(mesh: mesh, hull: ConvexHull(of: mesh.vertices),
                                                     current: ModelTransform.identity.rotation),
                                   file: file, line: line)
        var t = ModelTransform()
        t.rotation = choice.rotation
        return (t.applied(to: mesh, on: bed), choice)
    }

    func testBoxOnItsEdgeComesOutFlat() throws {
        // Balanced on one long edge.
        let onEdge = turned(boxMesh(from: [0, 0, 0], to: [30, 20, 10]), 45, around: [0, 1, 0])
        let (flat, choice) = try laidFlat(onEdge)
        XCTAssertTrue(choice.changed)
        // The biggest side (30 × 20) is down, so it stands 10 tall.
        XCTAssertEqual(flat.size.z, 10, accuracy: 1e-3)
        XCTAssertEqual(choice.after.contactArea, 600, accuracy: 0.1)
        XCTAssertEqual(choice.after.overhangArea, 0, accuracy: 0.1)
        XCTAssertEqual(choice.before.contactArea, 0, accuracy: 0.1)
    }

    func testTiltedPlateComesOutFlat() throws {
        // A thin plate at an angle that lines up with no axis at all.
        let tilted = turned(boxMesh(from: [-40, -25, 0], to: [40, 25, 2]), 37, around: [1, 2, 0.5])
        let (flat, choice) = try laidFlat(tilted)
        XCTAssertEqual(flat.size.z, 2, accuracy: 1e-3)
        XCTAssertEqual(flat.bounds!.min.z, 0, accuracy: 1e-4)
        // One whole 80 × 50 face is on the bed. (The plate may sit at any
        // angle around Z; Lay flat only tips it over.)
        XCTAssertEqual(choice.after.contactArea, 4000, accuracy: 1)
    }

    /// A table standing on its one leg has the whole underside of its top
    /// hanging in the air. Upside down it needs no support at all.
    func testTableGoesLegsUp() throws {
        let top = boxMesh(from: [0, 0, 20], to: [40, 40, 24])
        let leg = boxMesh(from: [15, 15, 0], to: [25, 25, 20])
        let table = Mesh(vertices: top.vertices + leg.vertices)
        let (flipped, choice) = try laidFlat(table)
        XCTAssertGreaterThan(choice.before.overhangArea, 1000)
        // Not quite zero: the two boxes are simply pushed together, so the
        // end of the leg is still there inside the top (10 × 10), now
        // facing down. A real overhang would be far more.
        XCTAssertEqual(choice.after.overhangArea, 100, accuracy: 0.1)
        XCTAssertEqual(choice.after.contactArea, 1600, accuracy: 0.1)
        // Layer 1 is now the wide top, not the narrow leg.
        let first = LayerSlicer.outlines(mesh: flipped, planes: [0.1]).areas[0]
        XCTAssertEqual(Clip.areaMM2(first), 1600, accuracy: 1)
    }

    /// Pressing the button twice, or on a model that is fine, changes nothing.
    func testAlreadyFlatIsLeftAlone() throws {
        let plate = boxMesh(from: [0, 0, 0], to: [50, 30, 3])
        let (_, choice) = try laidFlat(plate)
        XCTAssertFalse(choice.changed)
        XCTAssertEqual(choice.rotation, ModelTransform.identity.rotation)
    }

    /// The result is a whole rotation that takes the user's own turns into
    /// account, not one that assumes the file's pose.
    func testStartsFromTheCurrentRotation() throws {
        let plate = boxMesh(from: [0, 0, 0], to: [50, 30, 3])
        var t = ModelTransform()
        t.rotate(degrees: 90, around: .x) // stood on its long edge
        t.rotate(degrees: 30, around: .z)
        let choice = try XCTUnwrap(AutoOrient.choose(mesh: plate, hull: ConvexHull(of: plate.vertices),
                                                     current: t.rotation))
        XCTAssertTrue(choice.changed)
        XCTAssertEqual(choice.before.height, 30, accuracy: 1e-2)
        t.rotation = choice.rotation
        XCTAssertEqual(t.applied(to: plate, on: bed).size.z, 3, accuracy: 1e-3)
    }

    /// Without a hull only the axis directions are tried; a box along the
    /// axes still gets laid down.
    func testWorksWithoutAHull() throws {
        let standing = boxMesh(from: [0, 0, 0], to: [5, 20, 60])
        let choice = try XCTUnwrap(AutoOrient.choose(mesh: standing, hull: nil,
                                                     current: ModelTransform.identity.rotation))
        var t = ModelTransform()
        t.rotation = choice.rotation
        XCTAssertEqual(t.applied(to: standing, on: bed).size.z, 5, accuracy: 1e-3)
    }

    /// A tall thin plate on a small foot. Stood on the foot it needs almost
    /// no support, but it is 102 mm tall on a 2 × 2 mm base. That must not
    /// count as sitting flat.
    func testDoesNotBalanceATallPartOnATinyFoot() throws {
        let plate = boxMesh(from: [0, 0, 2], to: [60, 3, 102])
        let foot = boxMesh(from: [29, 0.5, 0], to: [31, 2.5, 2])
        let part = Mesh(vertices: plate.vertices + foot.vertices)
        let (_, choice) = try laidFlat(part)
        XCTAssertFalse(choice.before.sitsFlat)
        XCTAssertTrue(choice.changed)
        XCTAssertTrue(choice.after.sitsFlat)
        XCTAssertLessThan(choice.after.height, 10)
        XCTAssertGreaterThan(choice.after.contactArea, 5000)
    }

    /// The "sits flat" rule is lenient: a 20 × 20 × 80 pillar on its end
    /// counts as properly held down.
    func testAPillarSitsFlat() throws {
        let pillar = boxMesh(from: [0, 0, 0], to: [20, 20, 80])
        let choice = try XCTUnwrap(AutoOrient.choose(mesh: pillar, hull: ConvexHull(of: pillar.vertices),
                                                     current: ModelTransform.identity.rotation))
        XCTAssertTrue(choice.before.sitsFlat)
    }

    /// A round bar standing on its end stays standing: lying down it would
    /// touch the bed along a line only, and need support along both sides.
    func testRoundBarStaysUpright() throws {
        var v = [SIMD3<Float>]()
        let n = 48, r: Float = 10, h: Float = 80
        for i in 0..<n {
            let a0 = Float(i) / Float(n) * 2 * .pi, a1 = Float(i + 1) / Float(n) * 2 * .pi
            let p0 = SIMD3<Float>(r * cos(a0), r * sin(a0), 0), p1 = SIMD3<Float>(r * cos(a1), r * sin(a1), 0)
            let up = SIMD3<Float>(0, 0, h)
            v += [[0, 0, 0], p1, p0]               // bottom, facing down
            v += [up, p0 + up, p1 + up]            // top
            v += [p0, p1, p1 + up, p0, p1 + up, p0 + up] // side
        }
        let bar = Mesh(vertices: v)
        let choice = try XCTUnwrap(AutoOrient.choose(mesh: bar, hull: ConvexHull(of: bar.vertices),
                                                     current: ModelTransform.identity.rotation))
        XCTAssertFalse(choice.changed)
        XCTAssertTrue(choice.before.sitsFlat)
        XCTAssertEqual(choice.before.overhangArea, 0, accuracy: 0.1)
    }

    /// A smooth pebble (a squashed ball, 80 × 50 × 12) saved at an odd
    /// angle. It has no flat side at all, so it should end up lying at its
    /// lowest, not leaning on whichever facet hides the most overhang.
    /// (The clamshell box that prompted this feature is such a model.)
    func testPebbleWithNoFlatSideLiesAtItsLowest() throws {
        var v = [SIMD3<Float>]()
        let rings = 40, spokes = 80
        func point(_ i: Int, _ j: Int) -> SIMD3<Float> {
            let lat = Float(i) / Float(rings) * .pi, lon = Float(j) / Float(spokes) * 2 * .pi
            // The poles lie along X, the long way, so the fan of thin
            // triangles there is nowhere near the pebble's flat faces.
            return [40 * cos(lat), 25 * sin(lat) * cos(lon), 6 * sin(lat) * sin(lon)]
        }
        for i in 0..<rings {
            for j in 0..<spokes {
                let a = point(i, j), b = point(i + 1, j), c = point(i + 1, j + 1), d = point(i, j + 1)
                v += [a, b, c, a, c, d]
            }
        }
        let pebble = turned(Mesh(vertices: v), 52, around: [0.3, 1, -0.4])
        XCTAssertGreaterThan(pebble.size.z, 30)
        let (flat, choice) = try laidFlat(pebble)
        XCTAssertTrue(choice.changed)
        // Its true thickness is 12. Poses within 1% of the model's length
        // (0.8 mm here) count as equally low, so allow that much.
        XCTAssertEqual(flat.size.z, 12, accuracy: 0.9)
    }

    func testShortestTurnHandlesAHalfTurn() {
        let q = AutoOrient.shortestTurn(from: [0, 0, 1], to: [0, 0, -1])
        XCTAssertLessThan(simd_distance(simd_act(q, SIMD3<Float>(0, 0, 1)), [0, 0, -1]), 1e-5)
    }
}
