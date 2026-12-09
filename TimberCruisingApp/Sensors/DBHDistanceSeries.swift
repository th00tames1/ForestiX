import Foundation
import Common
import Models

/// Field-validation data lives apart from the tree inventory. A station exists
/// only after its complete photo, depth and metadata directory is committed.
public struct DBHDistanceSeries: Codable, Equatable, Sendable {
    public let id: UUID, treeID: String
    /// Untyped historical reference. Never infer an instrument for an old record.
    public let referenceCM: Double?
    public let tapeCM, caliperCM: Double?
    public let clinometerHeightM, laserHeightM: Double?
    // Optional for developer sessions started by an older build (DBH only).
    public let includeHeight: Bool?
    public static let heightPreference = "tc.distanceValidation.includeHeight"
    public static let modePreference = "tc.distanceValidation.fromMeasure"
    public static let activePreference = "tc.distanceValidation.active.v1"
    public static func fromMeasure(developer:Bool, enabled:Bool) -> Bool { developer && enabled }
    /// Resuming must never rebind previously captured stations to the chooser's next tree.
    public static func startOrResume(saved:Data,tree:String,tape:String = "",caliper:String = "",full:Bool,includeHeight:Bool,
                                     clinometer: String = "", laser: String = "", heightInFeet: Bool = false) throws -> Self {
        if !saved.isEmpty { return try JSONDecoder().decode(Self.self,from:saved) }
        return try Self(treeID:tree,includeHeight:full || includeHeight,
                        tapeCM:DistanceValidationLog.parse(tape),caliperCM:DistanceValidationLog.parse(caliper),
                        clinometerHeightM:DistanceValidationLog.parseHeight(clinometer,inFeet:heightInFeet),
                        laserHeightM:DistanceValidationLog.parseHeight(laser,inFeet:heightInFeet))
    }
    // Nearest whole tape inch, except the last one stays inside 5 m.
    public static func tapeInches(_ station: Int) -> Int {
        precondition((1...5).contains(station)); return [39,79,118,157,196][station-1]
    }
    public static func mark(_ station: Int) -> String {
        let i=tapeInches(station); return "\(station) m · \(i/12) ft \(i%12) in"
    }
    public static let directoryName = DistanceStationIntegrity.directory
    private static let commitLock = NSLock()
    public static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(directoryName, isDirectory: true)
    }
    public init(treeID: String, referenceCM: Double? = nil, includeHeight: Bool = false,
                tapeCM:Double? = nil, caliperCM:Double? = nil,
                clinometerHeightM:Double? = nil, laserHeightM:Double? = nil) throws {
        let tree = treeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tree.isEmpty else { throw FieldStudyError.invalid("Enter a tree ID.") }
        guard [referenceCM,tapeCM,caliperCM].compactMap({$0}).allSatisfy({$0.isFinite && $0>0}) else {
            throw FieldStudyError.invalid("Enter a positive reference diameter or leave it blank.")
        }
        self.tapeCM=tapeCM; self.caliperCM=caliperCM
        guard [clinometerHeightM,laserHeightM].compactMap({$0}).allSatisfy({$0.isFinite && $0>0}) else {
            throw FieldStudyError.invalid("Enter a positive reference height or leave it blank.")
        }
        self.clinometerHeightM=clinometerHeightM; self.laserHeightM=laserHeightM
        self.id = UUID(); self.treeID = tree; self.referenceCM = referenceCM; self.includeHeight = includeHeight
    }
    func folder(_ root: URL) -> URL { root.appendingPathComponent(id.uuidString.lowercased()) }
    public func hasStationFolder(_ station:Int, in root:URL = Self.root) -> Bool {
        FileManager.default.fileExists(atPath:folder(root).appendingPathComponent("\(station)m").path)
    }
    public func next(in root: URL = Self.root, startingAt first: Int = 1) -> Int? {
        (1...5).first { n in n >= first &&
            DistanceStationIntegrity.problem(at:folder(root).appendingPathComponent("\(n)m"),
                session:id.uuidString.lowercased(),station:n,tree:treeID) != nil
        }
    }
    public func heightSaved(in root: URL = Self.root) -> Bool {
        FileManager.default.fileExists(atPath:folder(root).appendingPathComponent("height.json").path)
    }
    public func saveHeight(_ r: HeightResult, measurementID: String, photo: String?, root: URL = Self.root) throws {
        guard includeHeight == true, next(in:root) == nil, HeightEstimator.canAccept(r),
              r.method == .vioWalkoffTangent, UUID(uuidString:measurementID) != nil, !heightSaved(in:root) else {
            throw FieldStudyError.invalid("A tracked height and five saved DBH stations are required.")
        }
        var row:[String:Any] = ["schema":"dbh_distance_height_v1","platform":"ios","tree_id":treeID,
            "session_id":id.uuidString.lowercased(),"measurement_id":measurementID,"height_m":r.heightM,
            "horizontal_distance_m":r.dHm,"base_angle_rad":r.alphaBaseRad,"top_angle_rad":r.alphaTopRad,
            "method":r.method.rawValue,"recorded_at":ISO8601DateFormatter().string(from:Date())]
        row["sigma_m"]=r.sigmaHm; row["photo"]=photo
        try JSONSerialization.data(withJSONObject:row).write(to:folder(root).appendingPathComponent("height.json"),options:.atomic)
    }
    public static func centreDistance(_ frame: ARDepthFrame, size: CGSize) -> Double? {
        guard let p = frame.viewMapping?.viewToDepth(x: size.width/2, y: size.height/2) else { return nil }
        return DBHRangeGuidance.median(centerX: p.x, centerY: p.y, width: frame.width, height: frame.height) { x,y in
            frame.confidence(atX: x,y: y) >= 1 ? frame.depth(atX: x,y: y) : 0
        }.map(Double.init)
    }
    public func save(station: Int, frame: ARDepthFrame, photo: RawCameraJPEG, size: CGSize,
                     observation: LiveStemObservation?, inferenceRan: Bool, root: URL = Self.root) throws -> Double? {
        guard DBHSnapshotIdentity.matches(frame: frame, image: photo.metadata), !photo.data.isEmpty,
              size.width > 1, size.height > 1 else { throw FieldStudyError.invalid("Paired camera inputs unavailable.") }
        let guide = observation?.mask != nil ? LiveStemMaskPreview.validGuide(observation?.guideExtent) : nil
        let geometry = guide.flatMap { DBHEstimator.bracketDepthGeometry(frame: frame, leftFraction: $0.leftFraction,
            rightFraction: $0.rightFraction, viewSize: size) }
        let result = geometry.flatMap { DBHEstimator.bracketChordEstimate(frames: [frame], guideAxis: $0.axis,
            leftFraction: $0.left, rightFraction: $0.right, calibration: .identity) }
        let cm = result.flatMap { $0.confidence != .red && $0.diameterCm.isFinite && $0.diameterCm > 0 ? Double($0.diameterCm) : nil }
        let fm = FileManager.default
        guard next(in: root) == station else { throw FieldStudyError.conflict("Station already saved or out of sequence.") }
        try RawCaptureStore.assertStorageAvailable()
        let measurementID = UUID().uuidString.lowercased()
        let temp = root.deletingLastPathComponent().appendingPathComponent(".dbh-staging-"+measurementID)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { if fm.fileExists(atPath: temp.path) { try? fm.removeItem(at: temp) } }
        let depth = try RawCaptureEvidenceIO.writeFrame(frame, role: "shutter", directory: temp)
        guard let image = try RawCaptureEvidenceIO.attachImage(photo.metadata, data: photo.data, file: nil,
                role: "shutter", directory: temp), image.file != nil else { throw FieldStudyError.invalid("Camera photo unavailable.") }
        func json<T: Encodable>(_ x: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(x)) }
        let null = NSNull()
        let meta: [String:Any] = [
            "schema":"dbh_distance_station_v1", "platform":"ios", "session_id":id.uuidString.lowercased(),
            "recorded_at":ISO8601DateFormatter().string(from: Date()),
            "measurement_id":measurementID, "tree_id":treeID, "reference_dbh_cm":referenceCM as Any? ?? null,
            "dtape_dbh_cm_at_start":tapeCM as Any? ?? null, "caliper_dbh_cm_at_start":caliperCM as Any? ?? null,
            "clinometer_height_m_at_start":clinometerHeightM as Any? ?? null, "laser_height_m_at_start":laserHeightM as Any? ?? null,
            "target_distance_m":station, "sensor_center_distance_m":Self.centreDistance(frame,size:size) as Any? ?? null,
            "tape_mark_inches":Self.tapeInches(station),"tape_mark_m":Double(Self.tapeInches(station))*0.0254,
            "auto_dbh_cm":cm as Any? ?? null, "viewport_size":[size.width,size.height],
            "screen_bracket":guide.map { [$0.leftFraction,$0.rightFraction] } as Any? ?? null,
            "screen_mask":observation?.mask.map { ["width":$0.width,"height":$0.height,"runs":$0.runs.map { [$0.row,$0.start,$0.end] }] as [String:Any] } as Any? ?? null,
            "model":"yolo26_alignment.onnx", "inference_ran":inferenceRan, "calibration":"identity",
            "depth_source":"arkit_scene_depth",
            "auto_status":cm != nil ? "measured" : !inferenceRan ? "inference_unavailable" : guide == nil ? "no_centered_bracket" : "depth_not_qualified",
            "frame":try json(depth), "image":try json(image)]
        try JSONSerialization.data(withJSONObject: meta, options: [.sortedKeys]).write(to: temp.appendingPathComponent("station.json"), options: .atomic)
        let parent = folder(root)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let session = id.uuidString.lowercased()
        if let bad = DistanceStationIntegrity.problem(at:temp,session:session,station:station,tree:treeID) {
            throw FieldStudyError.invalid("Could not verify "+bad+". Retry this station.")
        }
        try Self.commitLock.withLock {
            let dest = parent.appendingPathComponent("\(station)m")
            var backup: URL?
            if fm.fileExists(atPath:dest.path) {
                guard DistanceStationIntegrity.problem(at:dest,session:session,station:station,tree:treeID) != nil else {
                    throw FieldStudyError.conflict("Station already saved.")
                }
                let recovery = root.deletingLastPathComponent().appendingPathComponent("dbh-distance-recovery/"+session)
                try fm.createDirectory(at:recovery,withIntermediateDirectories:true)
                let old = recovery.appendingPathComponent("\(station)m-"+measurementID)
                try fm.moveItem(at:dest,to:old); backup = old
            }
            do { try fm.moveItem(at:temp,to:dest) }
            catch { if let backup { try? fm.moveItem(at:backup,to:dest) }; throw error }
        }
        return cm
    }
}
