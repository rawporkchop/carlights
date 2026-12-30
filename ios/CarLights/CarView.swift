import RealityKit
import SwiftUI

/// The car in 3D (Civic.usdz). Doors swing open with the live car state, the
/// footwells light up in the current LED colour, and the car floats on a glow
/// of that colour.
///
/// Model: "honda civic" by ItsDiyor, CC BY 4.0
/// (https://sketchfab.com/3d-models/honda-civic-81317a396a1947d48fa17d1c1cb20108),
/// modified: Si spoiler colour, badges, no plates. See tools/civic-model/.
/// A tap on the car, in the car view's unit square (0...1, top left origin).
struct CarTap: Equatable {
    var point: CGPoint
    var aspect: CGFloat
    var id = UUID()
}

struct CarView: View {
    static let height: CGFloat = 300
    let status: CarStatus?
    let glow: Color?
    /// Set in demo mode: taps on a door report its index (CarStatus.doorOpen order).
    var onDoorTap: ((Int) -> Void)? = nil
    /// Taps forwarded from the scroll view in front of the car.
    var tap: CarTap? = nil
    /// The full screen in global coordinates, so the fade strip can draw the
    /// app background exactly where it already is.
    var screen: CGRect = .zero
    @State private var scene = CarScene()

    var body: some View {
        ZStack {
            floor
            // The reflection, drawn solid in a view of its own and faded here as
            // one picture. (Faded inside RealityKit, parts stop hiding the ones
            // behind them and you see through it into the cabin.)
            RealityView { content in
                content.camera = .virtual
                if let roots = await scene.load() { content.add(roots.reflection) }
            }
            .opacity(scene.ready ? 0.3 : 0)
            .allowsHitTesting(false)
            RealityView { content in
                content.camera = .virtual
                if let roots = await scene.load() { content.add(roots.car) }
            } update: { _ in
                scene.apply(status: status, glow: glow)
            }
            .opacity(scene.ready ? 1 : 0)
            .allowsHitTesting(false)

            fadeStrip


            VStack {
                Spacer()
                badges
            }
        }
        .animation(.easeOut(duration: 0.6), value: scene.ready)
        .onChange(of: tap) { _, t in
            guard let t, let onDoorTap, let i = scene.door(at: t.point, aspect: Float(t.aspect)) else { return }
            onDoorTap(i)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    /// Behind the car: a slight vignette of the active LED colour, and a soft
    /// contact shadow under the car. Plain SwiftUI, so neither has an edge.
    private var floor: some View {
        ZStack {
            if let glow {
                Rectangle()
                    .fill(EllipticalGradient(stops: [.init(color: glow.opacity(0.22), location: 0),
                                                     .init(color: glow.opacity(0.08), location: 0.55),
                                                     .init(color: .clear, location: 1)],
                                             center: .init(x: 0.5, y: 0.6)))
                    .padding(-40)
            }
            Ellipse()
                .fill(.black.opacity(0.55))
                .frame(width: 235, height: 40)
                .blur(radius: 14)
                .rotationEffect(.degrees(-9))
                .offset(x: 6, y: 52)
        }
        .allowsHitTesting(false)
    }

    /// The lower edge of the car area, where the reflection runs out: a copy of
    /// the app background at the very same screen position, faded in. Plain
    /// gradients, so nothing is composited on top of the 3D view's pixels.
    private var fadeStrip: some View {
        GeometryReader { g in
            let f = g.frame(in: .global)
            AppBackground(color: glow)
                .frame(width: screen.width, height: screen.height)
                .offset(x: screen.minX - f.minX, y: screen.minY - f.minY)
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0.62),
                                     .init(color: .black, location: 0.97)],
                             startPoint: .top, endPoint: .bottom))
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var badges: some View {
        if let status, status.powerLabel != nil || status.armed || lockText != nil {
            HStack(spacing: 10) {
                if let power = status.powerLabel {
                    Label(power, systemImage: "bolt.fill")
                }
                if let lockText {
                    Label(lockText, systemImage: lockText == "Locked" ? "lock.fill" : "lock.open.fill")
                }
                if status.armed {
                    Image(systemName: "shield.lefthalf.filled")
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
        }
    }

    /// "Locked" when every known door is locked, otherwise how many are unlocked.
    private var lockText: String? {
        guard let status else { return nil }
        let known = status.unlocked.compactMap { $0 }
        guard !known.isEmpty else { return nil }
        let open = known.filter { $0 }.count
        return open == 0 ? "Locked" : open == known.count ? "Unlocked" : "\(open) unlocked"
    }

    private var accessibilityText: String {
        guard let status else { return "Car, no data" }
        let names = ["driver", "passenger", "rear left", "rear right"]
        let open = names.indices.filter { status.doorOpen[$0] == true }.map { names[$0] }
        var parts = [open.isEmpty ? "All doors closed" : "Open: " + open.joined(separator: ", ")]
        if let lockText { parts.append(lockText) }
        if let power = status.powerLabel { parts.append(power) }
        return parts.joined(separator: ". ")
    }
}

/// Owns the RealityKit entities. Loaded once; `apply` is cheap and only
/// animates what changed.
@MainActor @Observable
final class CarScene {
    private(set) var ready = false

    @ObservationIgnored private let root = Entity()
    @ObservationIgnored private var car: Entity?
    // Indexed like CarStatus.doorOpen: driver (front left), passenger, rear left, rear right.
    // Each door has a twin in the reflection; poses are relative to the door's parent,
    // so the same pose works for both.
    @ObservationIgnored private var doors: [[Entity]] = [[], [], [], []]
    @ObservationIgnored private var closedPose: [Transform?] = [nil, nil, nil, nil]
    @ObservationIgnored private var openPose: [Transform?] = [nil, nil, nil, nil]
    @ObservationIgnored private var isOpen: [Bool] = [false, false, false, false]
    @ObservationIgnored private var footwellLights: [PointLightComponent] = []
    @ObservationIgnored private var footwellEntities: [Entity] = []
    @ObservationIgnored private var lastGlow: Color??
    @ObservationIgnored private var lightReceivers: [Entity] = []
    @ObservationIgnored private var tintLights: [Entity] = []
    @ObservationIgnored private var camera: Entity?
    private static let fov: Float = 24

    private static let doorNames = ["door_lf", "door_rf", "door_lr", "door_rr"]
    private static let openAngle: Float = .pi / 180 * 58

    @ObservationIgnored private let reflectionRoot = Entity()
    @ObservationIgnored private var loading: Task<Bool, Never>?

    /// Builds both scenes once (both RealityViews ask for them).
    func load() async -> (car: Entity, reflection: Entity)? {
        if loading == nil { loading = Task { await build() } }
        return await loading!.value ? (root, reflectionRoot) : nil
    }

    private func build() async -> Bool {
        guard let model = try? await Entity(named: "Civic", in: .main) else { return false }
        root.addChild(model)
        car = model

        // Centre the car on the origin, sitting on the ground (y = 0).
        let b = model.visualBounds(relativeTo: root)
        model.position -= SIMD3(b.center.x, b.min.y, b.center.z)

        // The reflection: a much lighter copy of the car (CivicReflection.usdz),
        // flipped through the floor, in its own scene (CarView fades that view).
        let mirror = (try? await Entity(named: "CivicReflection", in: .main)) ?? model.clone(recursive: true)
        mirror.position = model.position
        let reflection = Entity()
        reflection.scale = [1, -1, 1]
        reflection.addChild(mirror)
        reflectionRoot.addChild(reflection)
        // Draw both sides of every face: mirroring turns the triangles inside
        // out, and some of the underbody faces point into the car. The
        // reflection is drawn solid in its own view, so depth sorts it out.
        mirror.visit { e in
            guard var mc = e.components[ModelComponent.self] else { return }
            mc.materials = mc.materials.map { m in
                if var pbr = m as? PhysicallyBasedMaterial { pbr.faceCulling = .none; return pbr }
                if var un = m as? UnlitMaterial { un.faceCulling = .none; return un }
                return m
            }
            e.components.set(mc)
        }

        // Which way is front, and which way is left? Read them off the footwell
        // markers instead of trusting the exporter's axis conventions.
        func spot(_ name: String) -> SIMD3<Float>? {
            model.findEntity(named: name)?.position(relativeTo: root)
        }
        guard let lf = spot("footwell_lf"), let rf = spot("footwell_rf"), let lr = spot("footwell_lr") else { return false }
        var front = lf - lr; front.y = 0; front = normalize(front)
        var left = lf - rf; left.y = 0; left = normalize(left)
        let up = SIMD3<Float>(0, 1, 0)
        let center = model.visualBounds(relativeTo: root).center

        // Doors: open about the vertical axis through each door's hinge (its
        // origin), in whichever direction swings its free end outwards.
        for (i, name) in Self.doorNames.enumerated() {
            guard let door = model.findEntity(named: name), let parent = door.parent else { continue }
            doors[i] = [door] + [mirror.findEntity(named: name)].compactMap { $0 }
            let closed = Transform(matrix: door.transformMatrix(relativeTo: root))
            let doorCenter = door.visualBounds(relativeTo: root).center
            let arm = doorCenter - closed.translation
            let outward = dot(doorCenter - center, left) > 0 ? left : -left
            let plus = simd_quatf(angle: Self.openAngle, axis: up).act(arm)
            let minus = simd_quatf(angle: -Self.openAngle, axis: up).act(arm)
            let angle = dot(plus, outward) > dot(minus, outward) ? Self.openAngle : -Self.openAngle
            var open = closed
            open.rotation = simd_quatf(angle: angle, axis: up) * closed.rotation
            // back into the door's parent space
            let toParent = parent.transformMatrix(relativeTo: root).inverse
            closedPose[i] = door.transform
            openPose[i] = Transform(matrix: toParent * open.matrix)
        }

        // Tap targets: a box around each real door, moving with it.
        for door in doors.compactMap(\.first) {
            let b = door.visualBounds(relativeTo: door)
            door.components.set(CollisionComponent(shapes: [.generateBox(size: b.extents).offsetBy(translation: b.center)]))
            door.components.set(InputTargetComponent())
        }

        // Footwell lights, one per marker (real car only).
        for name in ["footwell_lf", "footwell_rf", "footwell_lr", "footwell_rr"] {
            guard let marker = model.findEntity(named: name) else { continue }
            let light = Entity()
            var c = PointLightComponent(color: .white, intensity: 0, attenuationRadius: 0.9)
            c.attenuationFalloffExponent = 2
            light.components.set(c)
            marker.addChild(light)
            footwellEntities.append(light)
            footwellLights.append(c)
        }

        // Camera: high front three-quarter view from the driver's side, nose towards the lower left.
        let cam = Entity()
        var pc = PerspectiveCameraComponent()
        pc.fieldOfViewInDegrees = Self.fov
        cam.components.set(pc)
        let eye = center + left * 6.6 + front * 5.6 + up * 4.4
        cam.look(at: center - up * 0.55, from: eye, relativeTo: root)
        root.addChild(cam)
        camera = cam
        reflectionRoot.addChild(cam.clone(recursive: false))     // same view of the reflection

        // Key light from high above, slightly in front, for highlights on the paint.
        let key = Entity()
        key.components.set(DirectionalLightComponent(color: .white, intensity: 1800))
        key.look(at: center, from: center + up * 6 + front * 1.6 + left * 1.2, relativeTo: root)
        root.addChild(key)
        reflectionRoot.addChild(key.clone(recursive: false))

        // Neutral studio lighting, built once; the colour comes from the tint
        // lights below, which change on the same frame as the background.
        lightReceivers = [model, mirror]
        await setEnvironment(tint: nil)
        for from in [center + up * 5 + left * 3 + front * 2,       // camera side, from above
                     center + up * 3 - left * 2 - front * 4] {     // rim from behind
            let l = Entity()
            l.components.set(DirectionalLightComponent(color: .black, intensity: 0))
            l.look(at: center, from: from, relativeTo: root)
            root.addChild(l)
            let twin = l.clone(recursive: false)
            reflectionRoot.addChild(twin)
            tintLights += [l, twin]
        }

        ready = true
        return true
    }

    /// Lights the car (and its reflection) with a small generated studio: a
    /// sky in the background tint, a bright soft band of light around the
    /// horizon, and a darker floor. Neutral grey when there's no tint.
    private func setEnvironment(tint: UIColor?) async {
        var r: CGFloat = 0.5, g: CGFloat = 0.5, b: CGFloat = 0.5
        if let tint {
            var a: CGFloat = 0
            tint.getRed(&r, green: &g, blue: &b, alpha: &a)
            // keep it a studio: pull the LED colour part-way towards grey
            r = 0.35 + 0.65 * r; g = 0.35 + 0.65 * g; b = 0.35 + 0.65 * b
        }
        guard let image = Self.studio(r: Float(r), g: Float(g), b: Float(b)),
              let env = try? await EnvironmentResource(equirectangular: image) else { return }
        // each scene has its own light source entity
        for (sceneRoot, receiver) in zip([root, reflectionRoot], lightReceivers) {
            sceneRoot.components.set(ImageBasedLightComponent(source: .single(env), intensityExponent: 1.3))
            receiver.visit { e in
                if e.components.has(ModelComponent.self) {
                    e.components.set(ImageBasedLightReceiverComponent(imageBasedLight: sceneRoot))
                }
            }
        }
    }

    /// Equirectangular studio image (top row = straight up).
    private static func studio(r: Float, g: Float, b: Float, width: Int = 256, height: Int = 128) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        for y in 0..<height {
            let v = Float(y) / Float(height - 1)          // 0 up, 0.5 horizon, 1 down
            let band = exp(-pow((v - 0.47) / 0.06, 2))    // soft light just above the horizon
            let sky: Float = v < 0.5 ? 0.55 + 0.25 * (1 - v * 2) : 0.18 * (1 - (v - 0.5) * 1.6)
            for x in 0..<width {
                let u = Float(x) / Float(width)
                // two broad softboxes around the car
                let boxes = 0.6 * max(exp(-pow((u - 0.25) / 0.07, 2)), exp(-pow((u - 0.7) / 0.09, 2))) * band
                let i = (y * width + x) * 4
                let lift = band * 0.55 + boxes
                data[i] = UInt8(clamping: Int(255 * min(1, r * sky + lift)))
                data[i + 1] = UInt8(clamping: Int(255 * min(1, g * sky + lift)))
                data[i + 2] = UInt8(clamping: Int(255 * min(1, b * sky + lift)))
            }
        }
        return ctx.makeImage()
    }

    /// The door under a point of the view (unit square, top left origin):
    /// a ray from the camera through that point, against the doors' tap boxes.
    func door(at p: CGPoint, aspect: Float) -> Int? {
        guard let cam = camera, let scene = root.scene else { return nil }
        let m = cam.transformMatrix(relativeTo: nil)
        func axis(_ c: SIMD4<Float>) -> SIMD3<Float> { normalize(SIMD3(c.x, c.y, c.z)) }
        let right = axis(m.columns.0), up = axis(m.columns.1), forward = -axis(m.columns.2)
        let t = tan(Self.fov / 2 * .pi / 180)
        let dir = normalize(forward + right * (Float(p.x) * 2 - 1) * t * aspect + up * (1 - Float(p.y) * 2) * t)
        let origin = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        for hit in scene.raycast(origin: origin, direction: dir, length: 50, query: .all) {
            if let i = doorIndex(of: hit.entity) { return i }
        }
        return nil
    }

    /// Which door (CarStatus.doorOpen index) an entity belongs to, if any.
    func doorIndex(of entity: Entity) -> Int? {
        var e: Entity? = entity
        while let cur = e {
            if let i = doors.firstIndex(where: { $0.first === cur }) { return i }
            e = cur.parent
        }
        return nil
    }

    func apply(status: CarStatus?, glow: Color?) {
        guard ready else { return }
        for i in doors.indices {
            guard let closed = closedPose[i], let opened = openPose[i] else { continue }
            let open = status?.doorOpen[i] == true
            guard open != isOpen[i] else { continue }
            isOpen[i] = open
            for door in doors[i] {
                door.move(to: open ? opened : closed, relativeTo: door.parent, duration: open ? 0.7 : 0.55,
                          timingFunction: .easeInOut)
            }
        }
        if lastGlow != .some(glow) {
            lastGlow = .some(glow)
            let ui = glow.map { UIColor($0) } ?? .black
            for (i, e) in footwellEntities.enumerated() {
                var c = footwellLights[i]
                c.color = ui
                c.intensity = glow == nil ? 0 : 2600
                footwellLights[i] = c
                e.components.set(c)
                e.isEnabled = glow != nil      // a light at zero intensity still costs a pass
            }
            for (i, l) in tintLights.enumerated() {
                l.components.set(DirectionalLightComponent(color: ui, intensity: glow == nil ? 0 : (i < 2 ? 1500 : 1100)))
                l.isEnabled = glow != nil
            }
        }
    }
}

private extension Entity {
    func visit(_ body: (Entity) -> Void) {
        body(self)
        for child in children { child.visit(body) }
    }
}
