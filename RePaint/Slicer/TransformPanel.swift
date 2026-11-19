import SwiftUI

/// The controls for turning, sizing and placing the model before slicing.
/// Shown beside the 3D view (Mac, iPad) or as a half-height sheet (iPhone),
/// so every change can be watched as it is made.
struct TransformPanel: View {
    let model: SlicerModel
    /// How far one press of a rotate button turns the model, in degrees.
    @State private var step: Float = 90

    var body: some View {
        Form {
            layFlat
            rotate
            size
            position
            Section {
                HStack {
                    Button("Undo", systemImage: "arrow.uturn.backward") { model.undo() }
                        .disabled(!model.canUndo)
                    Spacer()
                    Button("Reset", systemImage: "arrow.counterclockwise") { model.resetTransform() }
                        .disabled(model.isInFilePose)
                }
                .buttonStyle(.bordered)
            } footer: {
                PanelNote("Reset goes back to how the file was opened. Slicing always uses the model as shown here.")
            }
        }
        .formStyle(.grouped)
        // Only matters on an iPhone, where the panel is a sheet: half height
        // leaves the model visible, and it can still be orbited behind it.
        .presentationDetents([.medium, .large])
        .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        .presentationDragIndicator(.visible)
    }

    // MARK: - Lay flat

    private var layFlat: some View {
        Section {
            HStack {
                Button("Lay flat", systemImage: "arrow.down.to.line") {
                    Task { await model.layFlat() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isOrienting)
                if model.isOrienting { ProgressView().controlSize(.small) }
            }
            if let report = model.layFlatReport {
                PanelNote(describe(report)).foregroundStyle(.secondary)
            }
        } footer: {
            PanelNote("Looks for a flat side to sit the model on, and among those the way up that needs the least support. A model with no flat side is laid low instead. It doesn't know which side you want to look good or where the part needs to be strong, so check it and turn by hand if needed.")
        }
    }

    private func describe(_ c: AutoOrient.Choice) -> String {
        func area(_ a: Float) -> String { "\(a.formatted(.number.precision(.fractionLength(0)))) mm²" }
        func tall(_ h: Float) -> String { "\(h.formatted(.number.precision(.fractionLength(1)))) mm tall" }
        let r = c.after
        // Two different stories: sitting on a flat side, or (a shell, a
        // pebble) nothing flat to sit on. Telling the second one in bed
        // contact would read as "made it worse".
        let now = r.sitsFlat
            ? "\(area(r.contactArea)) flat on the bed, \(area(r.overhangArea)) overhanging, \(tall(r.height))"
            : "no flat side to sit on, so it lies at its lowest: \(tall(r.height)), with \(area(r.overhangArea)) overhanging that will need support"
        guard c.changed else {
            return "Left as it was; it found no better way up. Now: \(now)."
        }
        return "Turned. Now: \(now). Before: \(area(c.before.contactArea)) on the bed, \(area(c.before.overhangArea)) overhanging, \(tall(c.before.height)). Undo puts it back."
    }

    // MARK: - Rotate

    private var rotate: some View {
        Section {
            Picker("Step", selection: $step) {
                ForEach([1, 5, 15, 45, 90] as [Float], id: \.self) { Text("\(Int($0))°").tag($0) }
            }
            .pickerStyle(.segmented)
            ForEach(Axis.allCases, id: \.self) { axis in
                LabeledContent {
                    HStack {
                        Button("−\(Int(step))°", systemImage: "rotate.right") {
                            model.change { $0.rotate(degrees: -step, around: axis) }
                        }
                        Button("+\(Int(step))°", systemImage: "rotate.left") {
                            model.change { $0.rotate(degrees: step, around: axis) }
                        }
                    }
                    .buttonStyle(.bordered)
                    // Two buttons in one Form row would otherwise both fire
                    // on a tap anywhere in the row (iOS).
                    .buttonBorderShape(.roundedRectangle)
                } label: {
                    Text("About \(axis.rawValue)").foregroundStyle(Self.color(axis))
                }
            }
        } header: {
            Text("Rotate")
        } footer: {
            PanelNote("The axes are the bed's, drawn at its front-left corner: X red, Y green, Z blue (up). The model stays sitting on the bed as it turns.")
        }
    }

    /// The same colours as the bars in the 3D view (see `MeshScene`).
    private static func color(_ axis: Axis) -> Color {
        switch axis {
        case .x: Color(red: 0.9, green: 0.25, blue: 0.2)
        case .y: Color(red: 0.3, green: 0.75, blue: 0.3)
        case .z: Color(red: 0.25, green: 0.5, blue: 0.95)
        }
    }

    // MARK: - Size

    private var size: some View {
        Section("Size") {
            NumberRow(title: "Scale", unit: "%", step: 10, digits: 0,
                      value: Binding(get: { model.transform.scale * 100 },
                                     set: { new in model.change { $0.scale = new / 100 } }))
            if let placement = model.placement {
                LabeledContent("Size", value: "\(placement.size.millimetres) mm")
            }
        }
    }

    // MARK: - Position

    private var position: some View {
        Section {
            NumberRow(title: "X", unit: "mm", step: 5, digits: 1,
                      value: Binding(get: { model.transform.offset.x },
                                     set: { new in model.change { $0.offset.x = new } }))
            NumberRow(title: "Y", unit: "mm", step: 5, digits: 1,
                      value: Binding(get: { model.transform.offset.y },
                                     set: { new in model.change { $0.offset.y = new } }))
            NumberRow(title: "Above bed", unit: "mm", step: 1, digits: 1,
                      value: Binding(get: { model.transform.lift },
                                     set: { new in model.change { $0.lift = new } }))
            HStack {
                Button("Centre on bed", systemImage: "scope") { model.change { $0.centreOnBed() } }
                    .disabled(model.transform.offset == .zero)
                Button("Drop to bed", systemImage: "arrow.down.to.line.compact") { model.change { $0.dropToBed() } }
                    .disabled(model.transform.lift == 0)
            }
            .buttonStyle(.bordered)
        } header: {
            Text("Position")
        } footer: {
            PanelNote("X and Y are measured from the middle of the bed to the middle of the model. A negative height sinks the model into the bed; the part below is not printed.")
        }
    }
}

/// A number that can be typed or stepped, with its unit.
private struct NumberRow: View {
    let title: String
    let unit: String
    let step: Float
    let digits: Int
    @Binding var value: Float

    var body: some View {
        Stepper {
            LabeledContent(title) {
                HStack(spacing: 4) {
                    TextField(title, value: $value, format: .number.precision(.fractionLength(0...digits)))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 80)
                        #if os(iOS)
                        // The plain number pad has no minus key.
                        .keyboardType(.numbersAndPunctuation)
                        #endif
                    Text(unit).foregroundStyle(.secondary)
                }
            }
        } onIncrement: {
            value += step
        } onDecrement: {
            value -= step
        }
    }
}

/// Small explanatory text that wraps inside the panel's narrow column
/// instead of pushing it wider (the same Mac fix as in SlicerSettingsView).
private struct PanelNote: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
