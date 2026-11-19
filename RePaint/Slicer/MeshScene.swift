import SceneKit
import simd

/// Builds the 3D picture of the model sitting on the bed.
enum MeshScene {
    /// `mesh` is the model as it is in its file. It is built once; turning,
    /// scaling and moving it afterwards only changes one matrix (see
    /// `place`), which stays instant however many triangles there are.
    static func make(mesh: Mesh, placement: ModelTransform.Placement, bed: Bed,
                     overhangAngle: Double) -> SCNScene {
        let scene = SCNScene()

        // Printers call "up" Z; SceneKit calls it Y. Everything hangs off one
        // node that is tipped over, so the rest of the code can keep using
        // printer coordinates.
        let printer = SCNNode()
        printer.name = printerName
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

        setOverhangAngle(overhangAngle, in: scene)
        return scene
    }

    private static let modelName = "model"
    private static let printerName = "printer"
    private static let supportsName = "supports"

    // MARK: - Overhang tint

    /// Paints the model's overhanging surfaces red, on the graphics card.
    ///
    /// Doing it there, per pixel, means it follows the model as it is turned
    /// with no work at all on our side, even at 100,000 triangles. The rule
    /// is the one Lay flat uses: a surface facing down, flatter than the
    /// support angle, and not resting on the bed. (The slicer itself decides
    /// supports layer by layer, so the two agree closely but not exactly.)
    ///
    /// In the scene "up" is Y and the bed is at Y = 0 (see `make`).
    private static let overhangShader = """
    #pragma arguments
    float overhangCos;
    #pragma body
    float3 worldNormal = normalize((scn_frame.inverseViewTransform * float4(_surface.normal, 0.0)).xyz);
    float3 worldPoint = (scn_frame.inverseViewTransform * float4(_surface.position, 1.0)).xyz;
    if (-worldNormal.y > overhangCos && worldPoint.y > 0.3) {
        _surface.diffuse.rgb = mix(_surface.diffuse.rgb, float3(0.86, 0.12, 0.18), 0.85);
    }
    """

    /// `degrees` is the support angle from the slice settings, measured up
    /// from the bed.
    static func setOverhangAngle(_ degrees: Double, in scene: SCNScene) {
        let material = scene.rootNode.childNode(withName: modelName, recursively: true)?
            .geometry?.firstMaterial
        // A surface leaning `degrees` up from flat has a normal that far
        // from straight down.
        material?.setValue(Float(cos(min(max(degrees, 1), 89) * .pi / 180)), forKey: "overhangCos")
    }

    // MARK: - Supports

    /// Shows the supports of a finished slice as see-through green walls, or
    /// removes them when `walls` is empty. `walls` are triangles in bed
    /// coordinates (see `Supports.previewWalls`).
    static func setSupports(_ walls: [SIMD3<Float>], in scene: SCNScene) {
        guard let printer = scene.rootNode.childNode(withName: printerName, recursively: true) else { return }
        printer.childNode(withName: supportsName, recursively: false)?.removeFromParentNode()
        guard !walls.isEmpty else { return }

        let geometry = SCNGeometry(
            sources: [SCNGeometrySource(vertices: walls.map { SCNVector3($0) })],
            elements: [SCNGeometryElement(indices: Array(0..<UInt32(walls.count)), primitiveType: .triangles)])
        let material = SCNMaterial()
        material.diffuse.contents = CGColor(red: 0.2, green: 0.8, blue: 0.35, alpha: 1)
        // Flat colour needs no normals, and see-through keeps the model
        // visible behind its scaffolding.
        material.lightingModel = .constant
        material.transparency = 0.45
        material.isDoubleSided = true
        // Otherwise the nearest wall hides the ones behind it and the
        // columns look like solid blocks.
        material.writesToDepthBuffer = false
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        node.name = supportsName
        printer.addChildNode(node)
    }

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
        material.shaderModifiers = [.surface: overhangShader]
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }
}
