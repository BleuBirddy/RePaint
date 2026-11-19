import SceneKit
import simd

/// Builds the 3D picture of the model sitting on the bed.
enum MeshScene {
    /// `mesh` is the model as it is in its file. It is built once; turning,
    /// scaling and moving it afterwards only changes one matrix (see
    /// `place`), which stays instant however many triangles there are.
    static func make(mesh: Mesh, placement: ModelTransform.Placement, bed: Bed) -> SCNScene {
        let scene = SCNScene()

        // Printers call "up" Z; SceneKit calls it Y. Everything hangs off one
        // node that is tipped over, so the rest of the code can keep using
        // printer coordinates.
        let printer = SCNNode()
        printer.eulerAngles.x = -.pi / 2
        // Put the middle of the bed at the scene's origin so the camera
        // orbits around it.
        printer.position = SCNVector3(-bed.width / 2, 0, bed.depth / 2)
        scene.rootNode.addChildNode(printer)

        printer.addChildNode(bedNode(bed))
        printer.addChildNode(axesNode())
        let model = modelNode(mesh)
        model.name = modelName
        model.simdTransform = placement.matrix
        printer.addChildNode(model)

        let camera = SCNCamera()
        camera.zFar = 5000
        let cameraNode = SCNNode()
        cameraNode.camera = camera
        let reach = max(bed.width, bed.depth)
        cameraNode.position = SCNVector3(0, reach * 0.9, reach * 1.3)
        cameraNode.look(at: SCNVector3(0, placement.size.z / 2, 0))
        scene.rootNode.addChildNode(cameraNode)

        return scene
    }

    private static let modelName = "model"

    /// Moves the model already in the scene to a new pose.
    static func place(_ placement: ModelTransform.Placement, in scene: SCNScene) {
        scene.rootNode.childNode(withName: modelName, recursively: true)?.simdTransform = placement.matrix
    }

    /// Three short coloured bars at the bed's front-left corner (its
    /// origin), so "rotate about X" means something on screen. The usual
    /// colours: X red, Y green, Z blue.
    private static func axesNode() -> SCNNode {
        let node = SCNNode()
        let length: CGFloat = 30, thickness: CGFloat = 1.5
        let bars: [(SCNVector3, CGColor, SCNBox)] = [
            (SCNVector3(length / 2, 0, 0), CGColor(red: 0.9, green: 0.25, blue: 0.2, alpha: 1),
             SCNBox(width: length, height: thickness, length: thickness, chamferRadius: 0)),
            (SCNVector3(0, length / 2, 0), CGColor(red: 0.3, green: 0.75, blue: 0.3, alpha: 1),
             SCNBox(width: thickness, height: length, length: thickness, chamferRadius: 0)),
            (SCNVector3(0, 0, length / 2), CGColor(red: 0.25, green: 0.5, blue: 0.95, alpha: 1),
             SCNBox(width: thickness, height: thickness, length: length, chamferRadius: 0)),
        ]
        for (position, color, box) in bars {
            let material = SCNMaterial()
            material.diffuse.contents = color
            // Flat colour: the bars are a legend, not part of the lit model.
            material.lightingModel = .constant
            box.materials = [material]
            let bar = SCNNode(geometry: box)
            bar.position = position
            node.addChildNode(bar)
        }
        return node
    }

    private static func bedNode(_ bed: Bed) -> SCNNode {
        let plane = SCNPlane(width: CGFloat(bed.width), height: CGFloat(bed.depth))
        let material = SCNMaterial()
        material.diffuse.contents = CGColor(red: 0.22, green: 0.23, blue: 0.25, alpha: 1)
        // Visible from underneath too, so orbiting below doesn't hide the bed.
        material.isDoubleSided = true
        plane.materials = [material]
        let node = SCNNode(geometry: plane)
        node.position = SCNVector3(bed.width / 2, bed.depth / 2, 0)
        return node
    }

    private static func modelNode(_ mesh: Mesh) -> SCNNode {
        // One normal per triangle (repeated for its three corners) gives the
        // flat, faceted look that shows the real surface of an STL.
        var normals = [SCNVector3]()
        normals.reserveCapacity(mesh.vertices.count)
        for t in stride(from: 0, to: mesh.vertices.count, by: 3) {
            let a = mesh.vertices[t], b = mesh.vertices[t + 1], c = mesh.vertices[t + 2]
            let cross = simd_cross(b - a, c - a)
            // A triangle squashed to a line has no direction to face.
            let n = simd_length(cross) > 0 ? simd_normalize(cross) : SIMD3<Float>(0, 0, 1)
            normals.append(contentsOf: repeatElement(SCNVector3(n), count: 3))
        }

        let geometry = SCNGeometry(
            sources: [
                SCNGeometrySource(vertices: mesh.vertices.map { SCNVector3($0) }),
                SCNGeometrySource(normals: normals),
            ],
            elements: [
                SCNGeometryElement(indices: Array(0..<UInt32(mesh.vertices.count)),
                                   primitiveType: .triangles)
            ])
        let material = SCNMaterial()
        material.diffuse.contents = CGColor(red: 0.95, green: 0.55, blue: 0.15, alpha: 1)
        // STL files with inside-out triangles would otherwise show holes.
        material.isDoubleSided = true
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }
}
