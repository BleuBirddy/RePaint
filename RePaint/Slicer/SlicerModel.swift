import Foundation
import Observation
import SceneKit

/// What the screen shows: the loaded model, its sliced layers, and any
/// loading or slicing in progress.
@Observable
final class SlicerModel {
    /// The model exactly as it is in its file. What gets shown and sliced is
    /// this with `transform` applied.
    private(set) var mesh: Mesh?
    /// The model's outermost corners, enough to measure it in any pose
    /// without visiting every vertex. See `ConvexHull`.
    private var hull: ConvexHull?
    private(set) var scene: SCNScene?
    private(set) var fileName: String?
    private(set) var isLoading = false

    private(set) var result: SliceResult? {
        // The green supports in the 3D view belong to a slice; when the
        // slice goes (new model, new setting, model turned) so do they.
        didSet { if result == nil, let scene { MeshScene.setSupports([], in: scene) } }
    }
    private(set) var isSlicing = false
    private(set) var sliceProgress = 0.0

    var errorMessage: String?

    /// Changing any setting throws the sliced layers away: they were made
    /// with the old settings and would no longer match what is shown.
    var settings = SliceSettings() {
        didSet {
            guard settings != oldValue else { return }
            result = nil
            // The red overhang tint in the 3D view follows the support angle.
            if let scene { MeshScene.setOverhangAngle(settings.supportThresholdAngle, in: scene) }
        }
    }
    /// How the model is turned, sized and placed. Changing it throws the
    /// sliced layers away for the same reason a settings change does.
    /// Views should go through `change` so the step can be undone.
    private(set) var transform = ModelTransform() {
        didSet {
            guard transform != oldValue else { return }
            result = nil
            updatePlacement()
        }
    }
    /// Where the transform puts the model on the bed; nil with no model.
    private(set) var placement: ModelTransform.Placement?
    /// Earlier transforms, newest last, for Undo.
    private var undoStack = [ModelTransform]()
    var canUndo: Bool { !undoStack.isEmpty }
    var isInFilePose: Bool { transform == .identity }

    private(set) var isOrienting = false
    /// What Lay flat last did, shown under its button until the model is
    /// turned some other way.
    private(set) var layFlatReport: AutoOrient.Choice?

    /// True when the model came from the Painter tab instead of a file.
    private(set) var isPainting = false
    /// Goes up each time a model is loaded, so the screen can reset itself.
    private(set) var loadCount = 0
    let printer = PrinterProfile.bambuUntested
    var bed: Bed { printer.bed }

    /// Opens an STL file the user picked.
    func open(_ url: URL) async {
        var next = settings
        if isPainting {
            // Coming from a painting: put back the ordinary layer height and
            // infill, and drop the painting's filament swaps. Other choices
            // (supports and so on) stay as the user set them.
            let normal = SliceSettings()
            next.layerHeight = normal.layerHeight
            next.firstLayerHeight = normal.firstLayerHeight
            next.infillDensity = normal.infillDensity
            next.filamentSwaps = []
            next.firstSlot = normal.firstSlot
            next.firstFilamentName = ""
        }
        await load(name: url.lastPathComponent, settings: next, isPainting: false) {
            // Files picked in the Files app are outside the app's sandbox
            // until we ask for access; forgetting this gives a
            // "permission denied" that only shows on a real device.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
    }

    /// Takes a filament painting straight from the Painter tab, with the
    /// settings a painting needs: its own thin layers (first layer too, or
    /// the filament swaps would land at the wrong heights) and no hollow
    /// inside, because light has to pass through solid plastic.
    func openPainting(_ p: Painting) async {
        var painting = settings
        painting.layerHeight = p.layerHeight
        painting.firstLayerHeight = p.layerHeight
        painting.infillDensity = 1
        // A painting is a flat slab; supports would only get in the way.
        painting.supportMode = .off
        painting.firstSlot = 1
        painting.firstFilamentName = p.firstFilamentName
        painting.filamentSwaps = p.swaps
        let stl = p.stl
        await load(name: p.name + " painting.stl", settings: painting, isPainting: true) { stl }
    }

    private func load(name: String, settings newSettings: SliceSettings, isPainting painting: Bool,
                      read: @escaping @Sendable () throws -> Data) async {
        isLoading = true
        defer { isLoading = false }

        let bed = bed
        do {
            // Reading and parsing a big STL takes a moment, so it happens off
            // the main thread to keep the screen responsive.
            let (parsed, corners) = try await Task.detached {
                let parsed = try STLParser.parse(read())
                return (parsed, ConvexHull(of: parsed.vertices))
            }.value
            mesh = parsed
            hull = corners
            // A new model starts in its file's pose, centred on the bed.
            undoStack = []
            layFlatReport = nil
            transform = .identity
            updatePlacement()
            scene = placement.map {
                MeshScene.make(mesh: parsed, placement: $0, bed: bed,
                               overhangAngle: newSettings.supportThresholdAngle)
            }
            fileName = name
            settings = newSettings
            isPainting = painting
            // The old layers belong to the previous model.
            result = nil
            loadCount += 1
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Turning, sizing and moving

    /// Every edit to the transform comes through here, so each one is a
    /// step Undo can take back.
    func change(_ edit: (inout ModelTransform) -> Void) {
        var next = transform
        edit(&next)
        next.scale = min(max(next.scale, ModelTransform.scaleRange.lowerBound),
                         ModelTransform.scaleRange.upperBound)
        guard next != transform else { return }
        undoStack.append(transform)
        // Nobody steps back further than this, and it keeps the list small.
        if undoStack.count > 100 { undoStack.removeFirst() }
        // The report describes the pose Lay flat chose; after any other
        // change it would describe something no longer on screen.
        layFlatReport = nil
        transform = next
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        layFlatReport = nil
        transform = previous
    }

    /// Back to the pose the file was opened in. (Itself undoable.)
    func resetTransform() { change { $0 = .identity } }

    /// Picks the way up that rests the most surface on the bed with the
    /// least overhang. Position and size are kept; only the rotation changes.
    func layFlat() async {
        guard let mesh, !isOrienting else { return }
        isOrienting = true
        defer { isOrienting = false }

        let hull = hull
        let start = transform
        let angle = settings.supportThresholdAngle
        let choice = await Task.detached {
            AutoOrient.choose(mesh: mesh, hull: hull, current: start.rotation,
                              scale: start.scale, overhangAngle: angle)
        }.value
        // The model was turned by hand while this was thinking; the answer
        // belongs to a pose that is gone.
        guard let choice, transform == start else { return }
        if choice.changed { change { $0.rotation = choice.rotation } }
        layFlatReport = choice
    }

    private func updatePlacement() {
        guard let mesh else {
            placement = nil
            return
        }
        placement = transform.placement(of: hull?.points ?? mesh.vertices, on: bed)
        if let scene, let placement { MeshScene.place(placement, in: scene) }
    }

    /// False when any part of the model is outside the build volume.
    var isOnBed: Bool { placement.map(bed.contains) ?? false }

    func slice() async {
        guard let mesh, !isSlicing else { return }
        isSlicing = true
        sliceProgress = 0
        defer { isSlicing = false }

        let settings = settings
        let transform = transform
        let bed = bed
        let load = loadCount
        let (sliced, walls) = await Task.detached {
            // Moving every vertex of a big model takes a moment, so it is
            // done here, once per slice, not on every nudge of a control.
            let placed = transform.applied(to: mesh, on: bed)
            let sliced = Slicer.slice(mesh: placed, settings: settings) { fraction in
                // The slicer reports from its worker threads; the screen may
                // only be touched from the main one.
                Task { @MainActor in
                    // Reports can arrive out of order; never move the bar back.
                    self.sliceProgress = max(self.sliceProgress, fraction)
                }
            }
            return (sliced, Supports.previewWalls(for: sliced))
        }.value
        // If the model or a setting changed while slicing, these layers are
        // already out of date; showing them would be a lie.
        if transform == self.transform, settings == self.settings, load == loadCount {
            result = sliced
            if let scene { MeshScene.setSupports(walls, in: scene) }
        }
    }

    /// Whether the last slice built any supports (for the 3D view's legend).
    var hasSupports: Bool {
        result?.layers.contains { $0.paths.contains { $0.kind == .support } } ?? false
    }

    /// The finished G-code as a file ready to save, or nil before slicing.
    func gcodeDocument() async -> GCodeDocument? {
        guard let result else { return nil }
        let printer = printer
        let name = modelName
        let text = await Task.detached {
            GCodeWriter.write(result, printer: printer, modelName: name)
        }.value
        return GCodeDocument(text: text)
    }

    /// "benchy.stl" → "benchy.gcode"
    var gcodeFileName: String {
        (modelName as NSString).deletingPathExtension + ".gcode"
    }

    private var modelName: String { fileName ?? "model" }
}

/// What the Painter tab hands to the Slicer.
nonisolated struct Painting: Sendable {
    var stl: Data
    var name: String
    var layerHeight: Double
    /// The bottom filament, which the print starts with (AMS slot 1).
    var firstFilamentName: String
    /// One per further filament, in slots 2, 3, … in the Painter's order.
    var swaps: [FilamentSwap]
}
