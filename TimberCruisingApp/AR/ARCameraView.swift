// Phase 7.2 hardening — SwiftUI wrapper around RealityKit's ARView.
//
// The Phase 2 / 3 / 5 audit found that DBHScanScreen and HeightScanScreen
// were rendering only their overlay chrome over a
// black `Color.black.ignoresSafeArea()` placeholder — the actual camera
// feed never made it onto the screen. A real cruiser pointing the phone
// at a tree would just see a black rectangle with a guide line floating
// over it; nothing to align against.
//
// `ARCameraView` fixes that by attaching an `ARView` to the *same*
// `ARSession` instance the corresponding `ARKitSessionManager` is
// already running. The session's camera background renders through
// untouched, so the overlay chrome (guide line / crosshair / banner)
// floats over a live picture of the tree.
//
// World-anchored 3D markers
// -------------------------
// Callers can pass an `[ARSceneMarker]` array describing spheres /
// cylinders to render at specific world positions. Markers diff by id —
// the view keeps them attached to world-space anchors so they stay put
// when the cruiser moves the phone, even if the anchor briefly leaves
// the frame. Used by DBHScanScreen to overlay the fitted trunk cylinder
// and by HeightScanScreen to mark the anchor / top / base world points.

import SwiftUI
import Common

// MARK: - Public marker surface (cross-platform)

/// Declarative description of a 3D marker rendered inside the AR scene.
/// The concrete RealityKit entity is owned by `ARCameraView`'s
/// coordinator; callers just flip this value and SwiftUI diffs it.
public struct ARSceneMarker: Identifiable, Equatable {

    public enum Shape: Equatable {
        /// Filled sphere — used for anchor / top / base point pins.
        case sphere(radiusM: Float)
        /// Vertical cylinder (Y-up) — used for the fitted DBH trunk.
        /// `heightM` is the total visual height; the cylinder is centred
        /// on `worldPosition`.
        case cylinder(radiusM: Float, heightM: Float)
        /// Flat horizontal ring outline (annulus in the XZ plane, Y-up
        /// normal). Used for the sampling-plot boundary so we draw just
        /// the rim — a filled translucent disk that wide (up to 30 m
        /// radius) created huge transparent overdraw and tanked the frame
        /// rate. `radiusM` is the centre-line radius; `thicknessM` is the
        /// rim band width.
        case ring(radiusM: Float, thicknessM: Float)
        /// A DOUGHNUT — a tube bent into a circle — as distinct from `ring`,
        /// which is a flat washer lying in the XZ plane.
        ///
        /// The plot boundary is a `ring` and should stay one: it lies on the
        /// ground and is looked at from above, where a flat band reads
        /// perfectly and a tube would only look bulbous. The BREAST-HEIGHT
        /// marker is the opposite case. It sits at 1.37 m, so a cruiser
        /// holding the phone at chest height looks at it almost exactly
        /// edge-on — and edge-on a flat disc collapses to a hairline across
        /// the bark, at the one moment it has to be readable. A tube has the
        /// same silhouette from every direction.
        ///
        /// `tubeM` is the tube's DIAMETER.
        case torus(radiusM: Float, tubeM: Float)
    }

    public let id: UUID
    public var worldPosition: SIMD3<Float>
    public var shape: Shape
    /// sRGB colour, straight 0…1 channels. Alpha < 1 yields a translucent
    /// material so the camera feed shows through (useful for the DBH
    /// cylinder). Keep saturated for visibility against foliage.
    public var colorRGBA: SIMD4<Float>
    /// When true the marker is rescaled proportionally to camera distance
    /// (clamped) so its APPARENT (on-screen) size stays constant — a 8 cm
    /// sphere is fine at 3 m but nearly invisible from 15 m across a
    /// height walk-off, and overwhelming at arm's length.
    public var scalesWithDistance: Bool
    /// When set, the marker is pinned to the ARKit `ARAnchor` with this
    /// identifier instead of a fixed world coordinate — `worldPosition`
    /// is then a LOCAL offset from the anchor's origin. RealityKit
    /// tracks the anchor's live transform, so ARKit world-map
    /// corrections (drift compensation, relocalization) move the marker
    /// with the anchor. If the anchor doesn't exist the marker simply
    /// doesn't render.
    ///
    /// NOTHING SETS THIS TODAY, and the sampling plot — which used to — is
    /// the reason. Two traps, both bitten in the field:
    ///
    ///  • BINDING IS ORDER-DEPENDENT. A screen that builds its ARView over a
    ///    session where the anchor ALREADY exists gets a scene that never
    ///    saw the anchor arrive, and the marker never renders at all. That
    ///    was field report 14: the plot overlay was invisible on the DBH and
    ///    Height screens while working on the sampling screen, which places
    ///    the anchor with its own view already up.
    ///  • IT CANNOT BE HIDDEN ON TRACKING LOSS. RealityKit keeps drawing at
    ///    the anchor's last transform, and a plot drawn where the plot is not
    ///    is worse than no plot at all.
    ///
    /// Geometry that must follow an anchor reads the pose itself and passes
    /// world coordinates — see `ActiveSamplingPlot.refreshTrackedCentre`.
    public var worldAnchorID: UUID?

    /// Visual-only tracking for a height sighting attached to its trunk.
    /// Keep the world-aligned offset, not any rotation of the underlying
    /// ARAnchor. `worldPosition` remains the seed while ARKit processes the
    /// add; rendering updates the existing mesh in place.
    public struct AnchorTranslation: Equatable {
        public let id: UUID
        public let offset: SIMD3<Float>

        public init(id: UUID, offset: SIMD3<Float>) {
            self.id = id
            self.offset = offset
        }
    }

    /// Takes precedence over identifier-based anchoring when present.
    public var anchorTranslation: AnchorTranslation?

    public init(id: UUID = UUID(),
                worldPosition: SIMD3<Float>,
                shape: Shape,
                colorRGBA: SIMD4<Float>,
                scalesWithDistance: Bool = false,
                worldAnchorID: UUID? = nil,
                anchorTranslation: AnchorTranslation? = nil) {
        self.id = id
        self.worldPosition = worldPosition
        self.shape = shape
        self.colorRGBA = colorRGBA
        self.scalesWithDistance = scalesWithDistance
        self.worldAnchorID = worldAnchorID
        self.anchorTranslation = anchorTranslation
    }
}

#if canImport(ARKit) && os(iOS)

import ARKit
import Combine
import RealityKit
import Sensors

public struct ARCameraView: UIViewRepresentable {

    public let session: ARSession
    /// The manager that OWNS `session`, when the view was built through the
    /// convenience initialiser. Needed only to report the viewport: every
    /// frame's view→depth mapping is built from the AR view's bounds, and
    /// the DBH bracket is measured through that mapping. nil on the
    /// non-ARKit stand-in and on any raw-session call site, where no bracket
    /// is measured either.
    public var sessionManager: ARKitSessionManager?
    public var debugMeshOverlay: Bool
    /// RealityKit scene-understanding occlusion: virtual content is
    /// hidden where the reconstructed world mesh sits in front of it,
    /// so the sampling ring visually passes BEHIND tree trunks instead
    /// of floating over everything. Per-ARView (each screen owns its
    /// own ARView over the shared session), so enabling it here never
    /// leaks into another screen — DBH / Height deliberately keep it
    /// OFF so their treetop spheres and subdued ring overlay stay
    /// visible through canopy. Requires the session configuration to
    /// run `sceneReconstruction` (all measure presets do on LiDAR
    /// hardware); on non-LiDAR devices the option is a harmless no-op.
    public var realWorldOcclusion: Bool
    public var sceneMarkers: [ARSceneMarker]
    /// Optional raycaster that gets bound to the underlying ARView on
    /// creation so callers can fire screen-centre raycasts (Height
    /// scan uses this for Anchor / Aim Top / Aim Base).
    public var raycaster: ARCenterRaycaster?

    public init(session: ARSession,
                debugMeshOverlay: Bool = false,
                realWorldOcclusion: Bool = false,
                sceneMarkers: [ARSceneMarker] = [],
                raycaster: ARCenterRaycaster? = nil) {
        self.session = session
        self.debugMeshOverlay = debugMeshOverlay
        self.realWorldOcclusion = realWorldOcclusion
        self.sceneMarkers = sceneMarkers
        self.raycaster = raycaster
    }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public final class Coordinator {
        /// Map marker.id → the AnchorEntity representing it in the scene.
        /// Used to diff on `updateUIView` so we don't tear down and
        /// rebuild every marker on every frame.
        var markerAnchors: [UUID: AnchorEntity] = [:]
        /// Cached shape per marker so we only rebuild the mesh when the
        /// shape itself changes (not when just the position moved).
        var markerShapes: [UUID: ARSceneMarker.Shape] = [:]
        /// World position the AnchorEntity was anchored at on creation.
        /// Needed because `AnchorEntity(world:)` pins the entity to that
        /// world point — mutating `transform.translation` afterwards
        /// adds an OFFSET relative to the anchored origin instead of
        /// repositioning, which doubled the rendered position on every
        /// rebuild and made previously-placed markers visibly jump.
        /// (For anchor-pinned markers this stores the LOCAL offset.)
        var markerPositions: [UUID: SIMD3<Float>] = [:]
        /// ARAnchor identifier a marker is pinned to (anchor-pinned
        /// markers only). Distinguishes the two anchoring modes when
        /// diffing — a marker that changes mode is torn down and rebuilt.
        var markerWorldAnchorIDs: [UUID: UUID] = [:]
        /// Sightings reuse a stationary scene entity and move only its mesh.
        var translatedMarkers: [UUID: ARSceneMarker.AnchorTranslation] = [:]
        /// Ids of markers that keep a constant APPARENT size — their child
        /// entity is rescaled every frame from the camera distance.
        var scalingIds: Set<UUID> = []
        /// Per-frame scene-update subscription driving the distance scaling.
        var updateSub: (any Cancellable)?
    }

    /// Distance scaling for markers flagged `scalesWithDistance`:
    /// `factor = (distance / 2.5) ^ 0.65`, clamped to [scaleMin, scaleMax].
    ///
    /// THE EXPONENT IS THE POINT. This used to be a plain `distance / 2.5`,
    /// i.e. exactly apparent-size-CONSTANT: a marker took up the same
    /// fraction of the screen at 20 m as at arm's length. That fixed a real
    /// defect — before it, a natural-size 8 cm sphere was invisible from a
    /// height walk-off — but it overshot. FIELD REPORT 2: standing back to
    /// sight a treetop, the ball covered the crown it was supposed to be
    /// marking.
    ///
    /// A marker should get smaller with distance, just far more slowly than
    /// perspective alone would take it. At 0.65 the apparent size falls off
    /// as d^-0.35: relative to the near-field size a marker reads 78 % at
    /// 5 m, 61 % at 10 m and 48 % at 20 m — still an unmissable dot from
    /// across a stand, no longer a blob over the target. Inside the
    /// reference distance nothing changes (2.5 m is exactly 1×).
    private static let scaleReferenceM: Float = 2.5
    /// How sharply apparent size falls off with range. 1.0 = constant
    /// on-screen size; 0 = no scaling at all (raw perspective).
    private static let scaleExponent: Float = 0.65
    /// Clamp floor — a point-blank marker shrinks no further than this.
    private static let scaleMin: Float = 0.4
    /// Clamp cap — a marker seen from across a stand stops growing here
    /// so it never balloons absurdly. 6× is ~40 m at the exponent above.
    private static let scaleMax: Float = 6.0

    /// The world-space scale a marker at `distance` metres should carry.
    static func distanceScale(_ distance: Float) -> Float {
        // A non-finite or non-positive distance can only come from a pose
        // that has not resolved; draw the marker at its natural size rather
        // than at whatever `pow` returns for it.
        guard distance.isFinite, distance > 0 else { return 1 }
        let raw = pow(distance / scaleReferenceM, scaleExponent)
        return min(scaleMax, max(scaleMin, raw))
    }

    /// Publishes the AR view's bounds + interface orientation to the
    /// session manager. Both are needed by `ARFrame.displayTransform`, and
    /// the orientation has to come from the window scene the view is
    /// actually in — a hard-coded `.portrait` would silently transpose the
    /// mapping on a landscape device.
    private func reportViewport(for view: ARView) {
        let size = view.bounds.size
        guard size.width > 1, size.height > 1 else { return }
        let orientation = view.window?.windowScene?.interfaceOrientation
            ?? UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.interfaceOrientation }
                .first
            ?? .portrait
        sessionManager?.reportViewport(size: size, orientation: orientation)
    }

    public func makeUIView(context: Context) -> ARView {
        let view = ARView(frame: .zero,
                          cameraMode: .ar,
                          automaticallyConfigureSession: false)
        // Attach to the externally-owned session — DO NOT call run() here;
        // the ARKitSessionManager owns the session lifecycle.
        view.session = session
        applyDebugOptions(to: view)
        applyOcclusion(to: view)
        view.renderOptions.insert(.disableMotionBlur)
        // Camera background fills behind any SwiftUI overlay we put
        // above this view — no need to set background colour.
        raycaster?.arview = view
        reportViewport(for: view)
        // Per-frame distance scaling for markers flagged
        // `scalesWithDistance` — keeps their apparent size readable when
        // the cruiser walks away (height walk-off can be 15–20 m out).
        let coordinator = context.coordinator
        let manager = sessionManager
        coordinator.updateSub = view.scene.subscribe(to: SceneEvents.Update.self) { [weak view, weak coordinator] _ in
            guard let view, let coordinator else { return }
            // A resize/rotation or lock change need not trigger a SwiftUI
            // update. Report the actual AR viewport before new depth arrives.
            if let orientation = view.window?.windowScene?.interfaceOrientation {
                manager?.reportViewport(size: view.bounds.size, orientation: orientation)
            }
            // Height sighting render poses come from the current tracked
            // anchor, not queued depth or a remove/add on a SwiftUI redraw.
            // All three spheres normally share one trunk: read its pose once.
            var lastTranslationID: UUID?
            var lastTranslation: SIMD3<Float>?
            for (markerID, follow) in coordinator.translatedMarkers {
                if follow.id != lastTranslationID {
                    lastTranslationID = follow.id
                    lastTranslation = manager?.trackedWorldAnchorPosition(id: follow.id)
                }
                guard let origin = lastTranslation,
                      let child = coordinator.markerAnchors[markerID]?.children.first else { continue }
                let position = origin + follow.offset
                guard position.x.isFinite, position.y.isFinite, position.z.isFinite,
                      coordinator.markerPositions[markerID] != position else { continue }
                child.setPosition(position, relativeTo: nil)
                coordinator.markerPositions[markerID] = position
            }
            guard !coordinator.scalingIds.isEmpty else { return }
            let cam = view.cameraTransform.translation
            for id in coordinator.scalingIds {
                guard let anchor = coordinator.markerAnchors[id] else { continue }
                // Live entity world position — correct for both
                // world-pinned anchors (equals the stored position) and
                // ARAnchor-pinned ones (tracks the anchor transform).
                let pos: SIMD3<Float>
                if coordinator.translatedMarkers[id] != nil, let child = anchor.children.first {
                    pos = child.position(relativeTo: nil)
                } else {
                    pos = anchor.position(relativeTo: nil)
                }
                let factor = Self.distanceScale(simd_distance(cam, pos))
                for child in anchor.children {
                    child.scale = SIMD3<Float>(repeating: factor)
                }
            }
        }
        return view
    }

    public func updateUIView(_ view: ARView, context: Context) {
        if view.session !== session {
            view.session = session
        }
        // Tell the session what viewport its frames are being displayed in.
        // Every frame's view→depth mapping is built from this, and the DBH
        // bracket is measured through that mapping — so a stale or missing
        // viewport is a wrong diameter, not a cosmetic issue. Reported on
        // every update so a rotation or a resize is picked up.
        reportViewport(for: view)
        applyDebugOptions(to: view)
        applyOcclusion(to: view)
        // Rebind on every update in case the binding instance changed
        // (SwiftUI can recreate helpers across view updates).
        if raycaster?.arview !== view {
            raycaster?.arview = view
        }
        applyMarkers(to: view, coordinator: context.coordinator)
    }

    private func applyDebugOptions(to view: ARView) {
        if debugMeshOverlay {
            view.debugOptions.insert(.showSceneUnderstanding)
        } else {
            view.debugOptions.remove(.showSceneUnderstanding)
        }
        // Feature points overlay was removed — cruisers found it noisy
        // and the mesh alone gives the same "is the scene tracked?"
        // signal. ARView ships with featurePoints off by default, so
        // explicit clearing is no longer needed.
    }

    /// Insert/remove the scene-understanding occlusion render option.
    /// Applied on make AND update (idempotent set ops) so a screen that
    /// flips the flag — or a recycled ARView — always converges on the
    /// requested state. Occlusion consumes the same LiDAR mesh the
    /// session's `sceneReconstruction` already builds; there is no
    /// extra per-frame CPU cost in our code.
    private func applyOcclusion(to view: ARView) {
        if realWorldOcclusion {
            view.environment.sceneUnderstanding.options.insert(.occlusion)
        } else {
            view.environment.sceneUnderstanding.options.remove(.occlusion)
        }
    }

    // MARK: - Marker diffing

    private func applyMarkers(to view: ARView, coordinator: Coordinator) {
        let newIds = Set(sceneMarkers.map(\.id))
        let oldIds = Set(coordinator.markerAnchors.keys)
        let newScalingIds = Set(
            sceneMarkers.filter(\.scalesWithDistance).map(\.id))
        // A marker that stops scaling (scalesWithDistance true → false while
        // keeping its id/position/shape) would otherwise stay frozen at the
        // last distance factor, since the per-frame updater only writes scale
        // for ids in `scalingIds`. Reset those entities back to natural size.
        for id in coordinator.scalingIds.subtracting(newScalingIds) {
            coordinator.markerAnchors[id]?.children.forEach { $0.scale = .one }
        }
        coordinator.scalingIds = newScalingIds

        // Remove anchors that have vanished from the list.
        for staleId in oldIds.subtracting(newIds) {
            if let anchor = coordinator.markerAnchors.removeValue(forKey: staleId) {
                view.scene.removeAnchor(anchor)
            }
            coordinator.markerShapes.removeValue(forKey: staleId)
            coordinator.markerPositions.removeValue(forKey: staleId)
            coordinator.markerWorldAnchorIDs.removeValue(forKey: staleId)
            coordinator.translatedMarkers.removeValue(forKey: staleId)
        }

        // Add new, re-anchor moved, or refresh shape on existing anchors.
        // We re-anchor (remove + re-add) when the world position changes
        // because `AnchorEntity(world:)` pins the entity at the supplied
        // world point and `transform.translation` is then a *child-space*
        // offset relative to that anchored origin — assigning the world
        // position back into translation doubles the rendered location.
        for marker in sceneMarkers {
            // A marker that switches anchoring mode or
            // moves to a different ARAnchor is torn down and rebuilt —
            // the AnchoringComponent target can't be redirected in place.
            let follow = marker.anchorTranslation
            let anchorID = follow == nil ? marker.worldAnchorID : nil
            if let existing = coordinator.markerAnchors[marker.id],
               coordinator.markerWorldAnchorIDs[marker.id] != anchorID
                   || (coordinator.translatedMarkers[marker.id] != nil) != (follow != nil) {
                view.scene.removeAnchor(existing)
                coordinator.markerAnchors.removeValue(forKey: marker.id)
                coordinator.markerShapes.removeValue(forKey: marker.id)
                coordinator.markerPositions.removeValue(forKey: marker.id)
                coordinator.markerWorldAnchorIDs.removeValue(forKey: marker.id)
                coordinator.translatedMarkers.removeValue(forKey: marker.id)
            }

            if let follow {
                // Unlike an identifier-targeted anchor, a stationary world
                // origin works even if the ARView was rebuilt after capture.
                // Neither a world-map correction nor a scene update detaches
                // the sphere from its parent.
                if let existing = coordinator.markerAnchors[marker.id] {
                    let sameReference = coordinator.translatedMarkers[marker.id] == follow
                    let position = (sameReference ? coordinator.markerPositions[marker.id] : nil)
                        ?? marker.worldPosition
                    if coordinator.markerShapes[marker.id] != marker.shape {
                        for child in existing.children { child.removeFromParent() }
                        let child = Self.makeEntity(for: marker)
                        existing.addChild(child)
                        child.setPosition(position, relativeTo: nil)
                        coordinator.markerShapes[marker.id] = marker.shape
                    } else if !sameReference {
                        existing.children.first?.setPosition(position, relativeTo: nil)
                    }
                    coordinator.markerPositions[marker.id] = position
                } else {
                    let anchor = AnchorEntity(world: SIMD3<Float>.zero)
                    let child = Self.makeEntity(for: marker)
                    child.position = marker.worldPosition
                    anchor.addChild(child)
                    view.scene.addAnchor(anchor)
                    coordinator.markerAnchors[marker.id] = anchor
                    coordinator.markerShapes[marker.id] = marker.shape
                    coordinator.markerPositions[marker.id] = marker.worldPosition
                }
                coordinator.translatedMarkers[marker.id] = follow
                continue
            }

            // ARAnchor-pinned markers: the AnchorEntity targets the
            // ARAnchor identifier and RealityKit tracks its transform —
            // `worldPosition` is a child-space offset, so moves and shape
            // changes are plain child mutations (no re-anchoring, ever).
            if let targetID = anchorID {
                if let existing = coordinator.markerAnchors[marker.id] {
                    if coordinator.markerShapes[marker.id] != marker.shape {
                        for child in existing.children {
                            child.removeFromParent()
                        }
                        let child = Self.makeEntity(for: marker)
                        child.position = marker.worldPosition
                        existing.addChild(child)
                        coordinator.markerShapes[marker.id] = marker.shape
                        coordinator.markerPositions[marker.id] = marker.worldPosition
                    } else if coordinator.markerPositions[marker.id] != marker.worldPosition {
                        for child in existing.children {
                            child.position = marker.worldPosition
                        }
                        coordinator.markerPositions[marker.id] = marker.worldPosition
                    }
                } else {
                    let anchor = AnchorEntity(.anchor(identifier: targetID))
                    let child = Self.makeEntity(for: marker)
                    child.position = marker.worldPosition
                    anchor.addChild(child)
                    view.scene.addAnchor(anchor)
                    coordinator.markerAnchors[marker.id] = anchor
                    coordinator.markerShapes[marker.id] = marker.shape
                    coordinator.markerPositions[marker.id] = marker.worldPosition
                    coordinator.markerWorldAnchorIDs[marker.id] = targetID
                }
                continue
            }

            if let existing = coordinator.markerAnchors[marker.id] {
                let storedPosition = coordinator.markerPositions[marker.id]
                // Dead-band: ignore sub-centimetre jitter so the live DBH
                // preview cylinder (whose centre wobbles a few mm at ~10 Hz)
                // doesn't tear down its anchor and regenerate its mesh every
                // frame — a real per-frame cost that showed up as scan-screen
                // churn. Only a ≥1 cm move re-anchors.
                let moved = storedPosition.map {
                    simd_distance($0, marker.worldPosition) >= 0.01
                } ?? true
                let shapeChanged = coordinator.markerShapes[marker.id] != marker.shape
                if moved {
                    // Reuse the existing child entity when the shape is
                    // unchanged so we move the mesh to the new anchor instead
                    // of rebuilding it (generateCylinder/Sphere is the costly
                    // part). AnchorEntity(world:) pins the entity, so the only
                    // way to reposition is to re-anchor.
                    let child: Entity
                    if !shapeChanged, let existingChild = existing.children.first {
                        existingChild.removeFromParent()
                        child = existingChild
                    } else {
                        child = Self.makeEntity(for: marker)
                    }
                    view.scene.removeAnchor(existing)
                    let anchor = AnchorEntity(world: marker.worldPosition)
                    anchor.addChild(child)
                    view.scene.addAnchor(anchor)
                    coordinator.markerAnchors[marker.id] = anchor
                    coordinator.markerShapes[marker.id] = marker.shape
                    coordinator.markerPositions[marker.id] = marker.worldPosition
                } else if shapeChanged {
                    for child in existing.children {
                        child.removeFromParent()
                    }
                    existing.addChild(Self.makeEntity(for: marker))
                    coordinator.markerShapes[marker.id] = marker.shape
                }
            } else {
                let anchor = AnchorEntity(world: marker.worldPosition)
                anchor.addChild(Self.makeEntity(for: marker))
                view.scene.addAnchor(anchor)
                coordinator.markerAnchors[marker.id] = anchor
                coordinator.markerShapes[marker.id] = marker.shape
                coordinator.markerPositions[marker.id] = marker.worldPosition
            }
        }
    }

    private static func makeEntity(for marker: ARSceneMarker) -> ModelEntity {
        // Rings render as flat unlit geometry (no normals needed, visible
        // from both sides). Spheres / cylinders keep the lit-vs-unlit
        // choice based on opacity.
        if case .ring(let r, let thickness) = marker.shape {
            let uiColor = UIColor(
                red:   CGFloat(marker.colorRGBA.x),
                green: CGFloat(marker.colorRGBA.y),
                blue:  CGFloat(marker.colorRGBA.z),
                alpha: CGFloat(marker.colorRGBA.w))
            let mesh = generateRing(radius: r, thickness: thickness, segments: 96)
            return ModelEntity(mesh: mesh, materials: [UnlitMaterial(color: uiColor)])
        }
        // Unlit for the same reason the flat rim is: the tube carries real
        // normals, but the marker has to read the same against sky and
        // against bark, and a lit doughnut goes dark on whichever side the
        // sun is not.
        if case .torus(let r, let tube) = marker.shape {
            let uiColor = UIColor(
                red:   CGFloat(marker.colorRGBA.x),
                green: CGFloat(marker.colorRGBA.y),
                blue:  CGFloat(marker.colorRGBA.z),
                alpha: CGFloat(marker.colorRGBA.w))
            let mesh = generateTorus(radius: r, tube: tube,
                                     majorSegments: 72, minorSegments: 10)
            return ModelEntity(mesh: mesh, materials: [UnlitMaterial(color: uiColor)])
        }

        let mesh: MeshResource = {
            switch marker.shape {
            case .sphere(let r):
                return .generateSphere(radius: r)
            case .cylinder(let r, let h):
                return .generateCylinder(height: h, radius: r)
            case .ring, .torus:
                return .generateSphere(radius: 0.01) // unreachable (handled above)
            }
        }()
        let uiColor = UIColor(
            red:   CGFloat(marker.colorRGBA.x),
            green: CGFloat(marker.colorRGBA.y),
            blue:  CGFloat(marker.colorRGBA.z),
            alpha: CGFloat(marker.colorRGBA.w))

        let isOpaque = marker.colorRGBA.w >= 0.999
        let isSphere: Bool
        if case .sphere = marker.shape { isSphere = true } else { isSphere = false }
        let emission = MarkerVisibility.minimumEmission(isSphere: isSphere, alpha: marker.colorRGBA.w)
        if emission > 0 {
            // Lit shading still gives the sphere depth. An emissive fill
            // keeps its lower hemisphere coloured when sighting a treetop.
            var material = PhysicallyBasedMaterial()
            material.baseColor = .init(tint: uiColor)
            material.roughness = .init(floatLiteral: 0.75)
            material.metallic = .init(floatLiteral: 0)
            material.emissiveColor = .init(color: uiColor)
            material.emissiveIntensity = emission
            return ModelEntity(mesh: mesh, materials: [material])
        }
        // Other geometry and translucent markers keep their existing material.
        let materials: [any RealityKit.Material] = isOpaque
            ? [SimpleMaterial(color: uiColor,
                              roughness: 0.5,
                              isMetallic: false)]
            : [UnlitMaterial(color: uiColor)]
        return ModelEntity(mesh: mesh, materials: materials)
    }

    /// Builds a flat, double-sided annulus (ring) mesh in the XZ plane,
    /// centred at the entity origin. Cheap (≈ 4·segments triangles) so a
    /// 30 m boundary costs nothing versus a filled translucent disk.
    /// A tube of diameter `tube` swept around a circle of radius `radius`,
    /// lying flat (the tube's centre-line in the XZ plane) so it goes round a
    /// trunk the way the flat rim did — but with a silhouette that does not
    /// vanish when it is looked at edge-on. See `Shape.torus`.
    private static func generateTorus(radius: Float,
                                      tube: Float,
                                      majorSegments: Int,
                                      minorSegments: Int) -> MeshResource {
        let minor = max(0.004, tube / 2)
        let major = max(0.01, radius)
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        positions.reserveCapacity(majorSegments * minorSegments)
        normals.reserveCapacity(majorSegments * minorSegments)
        for i in 0..<majorSegments {
            let a = Float(i) / Float(majorSegments) * 2 * .pi
            let ca = cos(a), sa = sin(a)
            for j in 0..<minorSegments {
                let b = Float(j) / Float(minorSegments) * 2 * .pi
                let cb = cos(b), sb = sin(b)
                positions.append(SIMD3<Float>((major + minor * cb) * ca,
                                              minor * sb,
                                              (major + minor * cb) * sa))
                normals.append(SIMD3<Float>(cb * ca, sb, cb * sa))
            }
        }
        var indices: [UInt32] = []
        indices.reserveCapacity(majorSegments * minorSegments * 6)
        for i in 0..<majorSegments {
            let ni = (i + 1) % majorSegments
            for j in 0..<minorSegments {
                let nj = (j + 1) % minorSegments
                let p0 = UInt32(i * minorSegments + j)
                let p1 = UInt32(ni * minorSegments + j)
                let p2 = UInt32(ni * minorSegments + nj)
                let p3 = UInt32(i * minorSegments + nj)
                indices.append(contentsOf: [p0, p1, p2, p0, p2, p3])
            }
        }
        var desc = MeshDescriptor(name: "torus")
        desc.positions = MeshBuffers.Positions(positions)
        desc.normals = MeshBuffers.Normals(normals)
        desc.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [desc])) ?? .generateSphere(radius: 0.01)
    }

    private static func generateRing(radius: Float,
                                     thickness: Float,
                                     segments: Int) -> MeshResource {
        let half = max(0.01, thickness / 2)
        let inner = max(0.001, radius - half)
        let outer = radius + half
        var positions: [SIMD3<Float>] = []
        positions.reserveCapacity(segments * 2)
        for i in 0..<segments {
            let a = Float(i) / Float(segments) * 2 * .pi
            let ca = cos(a), sa = sin(a)
            positions.append(SIMD3<Float>(inner * ca, 0, inner * sa))
            positions.append(SIMD3<Float>(outer * ca, 0, outer * sa))
        }
        var indices: [UInt32] = []
        indices.reserveCapacity(segments * 12)
        for i in 0..<segments {
            let i0 = UInt32(i * 2)
            let i1 = UInt32(i * 2 + 1)
            let next = (i + 1) % segments
            let i2 = UInt32(next * 2)
            let i3 = UInt32(next * 2 + 1)
            // Front-facing pair…
            indices.append(contentsOf: [i0, i1, i2, i2, i1, i3])
            // …plus reversed winding so the rim is visible from below too.
            indices.append(contentsOf: [i0, i2, i1, i2, i3, i1])
        }
        var desc = MeshDescriptor(name: "ring")
        desc.positions = MeshBuffers.Positions(positions)
        desc.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [desc])) ?? .generateSphere(radius: 0.01)
    }
}

#else

// Non-iOS hosts (macOS test runner) keep building. The placeholder is
// the same black rectangle DBHScanScreen used to show on its own.
public struct ARCameraView: View {
    public init(session: Any,
                debugMeshOverlay: Bool = false,
                realWorldOcclusion: Bool = false,
                sceneMarkers: [ARSceneMarker] = [],
                raycaster: ARCenterRaycaster? = nil) {}
    public var body: some View { Color.black }
}

#endif

// MARK: - Convenience initialiser bridged to ARKitSessionManager

#if canImport(ARKit) && os(iOS)
extension ARCameraView {
    public init(manager: ARKitSessionManager,
                debugMeshOverlay: Bool = false,
                realWorldOcclusion: Bool = false,
                sceneMarkers: [ARSceneMarker] = [],
                raycaster: ARCenterRaycaster? = nil) {
        self.init(session: manager.session,
                  debugMeshOverlay: debugMeshOverlay,
                  realWorldOcclusion: realWorldOcclusion,
                  sceneMarkers: sceneMarkers,
                  raycaster: raycaster)
        self.sessionManager = manager
    }
}
#else
extension ARCameraView {
    public init(manager: Any,
                debugMeshOverlay: Bool = false,
                realWorldOcclusion: Bool = false,
                sceneMarkers: [ARSceneMarker] = [],
                raycaster: ARCenterRaycaster? = nil) {
        self.init(session: manager,
                  debugMeshOverlay: debugMeshOverlay,
                  realWorldOcclusion: realWorldOcclusion,
                  sceneMarkers: sceneMarkers,
                  raycaster: raycaster)
    }
}
#endif
