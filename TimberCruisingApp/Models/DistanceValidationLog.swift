import Foundation

/// Metadata-only index: opening the log never reads a photo or a depth grid.
/// A session UUID identifies one validation tree, not five inventory readings.
public enum DistanceValidationLog {
    public struct Station: Decodable, Sendable {
        public let session_id, tree_id, measurement_id, recorded_at, auto_status: String
        public let target_distance_m: Int
        public let auto_dbh_cm, sensor_center_distance_m, reference_dbh_cm: Double?
        let dtape_dbh_cm_at_start, caliper_dbh_cm_at_start: Double?
    }
    private struct Edit: Codable {
        let session_id, tree_id, revision: String
        let dtape_dbh_cm, caliper_dbh_cm: Double?
    }
    private struct Height: Decodable { let session_id, tree_id: String; let height_m: Double }
    public struct Tree: Identifiable, Sendable {
        public let id, treeID: String
        public let stations: [Int:Station]
        public let tape, caliper, legacy, height: Double?
        public let issue, revision: String?
        public var date: String { stations.values.map(\.recorded_at).min() ?? "" }
    }
    public static func parse(_ text:String) throws -> Double? {
        let s=text.trimmingCharacters(in:.whitespacesAndNewlines)
        if s.isEmpty { return nil }
        guard let n=Double(s.replacingOccurrences(of:",",with:".")), n.isFinite, n>0 else {
            throw FieldStudyError.invalid("Enter a positive diameter in cm or leave it blank.")
        }
        return n
    }
    private static let lock=NSLock()
    private static func read<T:Decodable>(_ file:URL,_ type:T.Type) throws -> T {
        let info=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard info.isRegularFile==true, info.isSymbolicLink != true, (info.fileSize ?? Int.max)<=16*1024*1024 else {
            throw FieldStudyError.invalid("Invalid validation metadata.")
        }
        return try JSONDecoder().decode(type,from:Data(contentsOf:file))
    }
    private static func tree(_ dir:URL) throws -> Tree? {
        let fm=FileManager.default, id=dir.lastPathComponent
        let info=try dir.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard UUID(uuidString:id) != nil, info.isDirectory==true, info.isSymbolicLink != true else { return nil }
        var rows=[Int:Station](), first:Station?, issue:String?
        for n in 1...5 {
            let sub=dir.appendingPathComponent("\(n)m")
            guard fm.fileExists(atPath:sub.path) else {continue}
            if let s=try? read(sub.appendingPathComponent("station.json"),Station.self),
               s.session_id==id, s.target_distance_m==n, !s.tree_id.isEmpty, UUID(uuidString:s.measurement_id) != nil,
               first==nil || first?.tree_id==s.tree_id {
                rows[n]=s; if first==nil {first=s}
            } else {issue="Unreadable station metadata."}
        }
        guard first != nil || issue != nil else {return nil}
        var tape=first?.dtape_dbh_cm_at_start, caliper=first?.caliper_dbh_cm_at_start, revision:String?, height:Double?
        let ref=dir.appendingPathComponent("references.json"), h=dir.appendingPathComponent("height.json")
        if fm.fileExists(atPath:ref.path) {
            if let e=try? read(ref,Edit.self),e.session_id==id,e.tree_id==first?.tree_id,UUID(uuidString:e.revision) != nil,
               [e.dtape_dbh_cm,e.caliper_dbh_cm].compactMap({$0}).allSatisfy({$0.isFinite && $0>0}) {
                tape=e.dtape_dbh_cm;caliper=e.caliper_dbh_cm;revision=e.revision
            } else {tape=nil;caliper=nil;issue="Unreadable reference metadata."}
        }
        if fm.fileExists(atPath:h.path) {
            if let value=try? read(h,Height.self),value.session_id==id,value.tree_id==first?.tree_id {height=value.height_m}
            else {issue="Unreadable height metadata."}
        }
        return Tree(id:id,treeID:first?.tree_id ?? id,stations:rows,tape:tape,caliper:caliper,legacy:first?.reference_dbh_cm,
                    height:height,issue:issue,revision:revision)
    }
    public static func list(_ root:URL) throws -> [Tree] {
        guard FileManager.default.fileExists(atPath:root.path) else {return []}
        return try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil)
            .compactMap {try tree($0)}.sorted {($0.date,$0.id)>($1.date,$1.id)}
    }
    public static func update(_ snapshot:Tree,tape:String,caliper:String,root:URL) throws {
        let a=try parse(tape),b=try parse(caliper)
        try lock.withLock {
            let dir=root.appendingPathComponent(snapshot.id)
            guard let now=try tree(dir),now.treeID==snapshot.treeID,now.issue==nil,now.revision==snapshot.revision else {
                throw FieldStudyError.conflict("Record changed or unreadable. Reopen it before editing.")
            }
            let e=Edit(session_id:now.id,tree_id:now.treeID,revision:UUID().uuidString.lowercased(),dtape_dbh_cm:a,caliper_dbh_cm:b)
            try JSONEncoder().encode(e).write(to:dir.appendingPathComponent("references.json"),options:.atomic)
        }
    }
    public static func csv(_ trees:[Tree]) -> String {
        var lines=["session_id,tree_id,target_distance_m,measurement_id,recorded_at,auto_status,auto_dbh_cm,sensor_center_distance_m,dtape_dbh_cm,caliper_dbh_cm,legacy_reference_dbh_cm,height_m,metadata_warning"]
        func num(_ x:Double?)->String {x.map {String($0)} ?? ""}
        for t in trees {for n in 1...5 {
            let s=t.stations[n]
            let cells=[t.id,t.treeID,String(n),s?.measurement_id ?? "",s?.recorded_at ?? "",s?.auto_status ?? (t.issue==nil ? "not_captured":"unavailable"),
                num(s?.auto_dbh_cm),num(s?.sensor_center_distance_m),num(t.tape),num(t.caliper),num(t.legacy),num(t.height),t.issue ?? ""]
            lines.append(cells.map { "\"" + $0.replacingOccurrences(of:"\"",with:"\"\"") + "\"" }.joined(separator:","))
        }}
        return lines.joined(separator:"\r\n")+"\r\n"
    }
}
