import Foundation
import CryptoKit

/// Validate the evidence, not the estimate. A paired but uninformative depth
/// map (and a null DBH) is a legitimate field observation.
public enum DistanceStationIntegrity {
    public static let directory = "dbh-distance-validation"
    private struct Proof: Decodable { let file: String; let bytes: Int; let sha256: String }
    private struct Frame: Decodable {
        let width, height: Int
        let depth, confidence: Proof
        let source_frame_id: String
    }
    private struct Image: Decodable { let file: Proof; let source_frame_id: String }
    private struct Metadata: Decodable {
        let schema, platform, session_id, measurement_id, tree_id: String
        let target_distance_m: Int
        let frame: Frame; let image: Image
    }
    /// With an export inventory, compare against the bytes actually streamed
    /// into the ZIP; do not hash every depth grid a second time.
    public static func problem(at dir: URL, session: String, station: Int, tree: String? = nil,
                               exported: ((String) -> FieldExportFileProof?)? = nil) -> String? {
        let manifest = "station.json"
        do {
            let info = try dir.resourceValues(forKeys: [.isDirectoryKey,.isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true else { return manifest }
            let url = dir.appendingPathComponent(manifest)
            let file = try FieldExportFileTree.file(url,path:manifest)
            guard file.bytes <= 16*1024*1024 else { return manifest }
            let data = try Data(contentsOf:url)
            func digest(_ data: Data) -> String { SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined() }
            if let exported, exported(manifest)?.sha256 != digest(data) { return manifest }
            let m = try JSONDecoder().decode(Metadata.self,from:data)
            guard m.schema == "dbh_distance_station_v1", m.platform == "ios",
                  UUID(uuidString:session) != nil, m.session_id == session, UUID(uuidString:m.measurement_id) != nil,
                  !m.tree_id.isEmpty, tree == nil || tree == m.tree_id, m.target_distance_m == station,
                  !m.image.source_frame_id.isEmpty, m.image.source_frame_id == m.frame.source_frame_id,
                  (1...4096).contains(m.frame.width), (1...4096).contains(m.frame.height) else { return manifest }
            let pixels = m.frame.width*m.frame.height
            for (p,name,size) in [(m.image.file,"image_shutter.jpg",m.image.file.bytes),
                                  (m.frame.depth,"input_shutter.f32",pixels*4),(m.frame.confidence,"input_shutter.conf",pixels)] {
                guard p.file == name, (1...32*1024*1024).contains(size), p.bytes == size else { return name }
                if let exported {
                    guard let proof = exported(name), proof.bytes == UInt64(size), proof.sha256 == p.sha256 else { return name }
                } else {
                    let payload = dir.appendingPathComponent(name)
                    guard (try? FieldExportFileTree.file(payload,path:name).bytes) == UInt64(size),
                          let bytes = try? Data(contentsOf:payload,options:.mappedIfSafe), digest(bytes) == p.sha256 else { return name }
                }
            }
            return nil
        } catch { return manifest }
    }

    static func audit(root: URL, inventory: [String:FieldExportFileProof]) throws -> [FieldExportIssue] {
        let fm = FileManager.default
        guard fm.fileExists(atPath:root.path) else { return [] }
        var issues: [FieldExportIssue] = []
        for dir in try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil) {
            let session = dir.lastPathComponent
            if session == DistanceValidationLog.deletionIndexName { continue }
            let prefix = "application/"+directory+"/"+session+"/"
            guard UUID(uuidString:session) != nil else { issues.append(.init("invalid_distance_session",prefix)); continue }
            let names = Set(try fm.contentsOfDirectory(atPath:dir.path))
            // An early stop has no trailing stations. A later station or a
            // linked height, however, proves all preceding stations were owed.
            let last = names.contains("height.json") ? 5 : (1...5).last(where:{names.contains("\($0)m")}) ?? 0
            for n in (1...5) where n <= last {
                let part = "\(n)m/"
                if let bad = problem(at:dir.appendingPathComponent(part),session:session,station:n,
                                     exported:{inventory[prefix+part+$0]}) {
                    issues.append(.init("incomplete_distance_station",prefix+part+bad))
                }
            }
        }
        return issues
    }
}
