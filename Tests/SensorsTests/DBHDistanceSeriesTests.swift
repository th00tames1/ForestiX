import XCTest
import Common
import Models
import simd
@testable import Sensors

final class DBHDistanceSeriesTests: XCTestCase {
    func testMeasureToggleAndFreshRouting() throws {
        for dev in [false,true] { for enabled in [false,true] {
            XCTAssertEqual(DBHDistanceSeries.fromMeasure(developer:dev,enabled:enabled),dev && enabled)
        } }
        for full in [false,true] { for height in [false,true] {
            let s=try DBHDistanceSeries.start(tree:" A ",tape:"18,5",caliper:"17",full:full,includeHeight:height)
            XCTAssertEqual(s.treeID,"A");XCTAssertNil(s.referenceCM);XCTAssertEqual(s.tapeCM,18.5);XCTAssertEqual(s.caliperCM,17);XCTAssertEqual(s.includeHeight,full || height)
            let next=try DBHDistanceSeries.start(tree:"B",full:!full,includeHeight:!height)
            XCTAssertNotEqual(s.id,next.id);XCTAssertEqual(next.treeID,"B");XCTAssertNil(next.tapeCM)
        } }
        XCTAssertNil(try DBHDistanceSeries.start(tree:"A",full:true,includeHeight:true).tapeCM)
        XCTAssertThrowsError(try DBHDistanceSeries.start(tree:" ",full:true,includeHeight:true))
        XCTAssertThrowsError(try DBHDistanceSeries.start(tree:"A",tape:"-1",full:true,includeHeight:true))
    }
    let size = CGSize(width:80,height:10)
    private func inputs(_ z: Float = 1) -> (ARDepthFrame,RawCameraJPEG) {
        let t = 12.0
        let f = ARDepthFrame(width:80,height:10,depth:Array(repeating:z,count:800),confidence:Array(repeating:2,count:800),
            intrinsics:simd_float3x3(.init(100,0,0),.init(0,100,0),.init(40,5,1)),cameraPoseWorld:matrix_identity_float4x4,
            timestamp:t,viewMapping:.init(a:1,b:0,tx:0,c:0,d:1,ty:0),dbhDepthInputPolicy:DBHMeasurementDepth.sensorConfidence)
        let m = RawCapturedImage(role:"reference",file:nil,width:80,height:10,cameraFrameSeconds:t,imageSensorSeconds:nil,
            timeSource:"synthetic",intrinsics:[100,0,0,0,100,0,40,5,1],cameraPose:RawCaptureMatrix.flat(matrix_identity_float4x4),
            viewToImage:[1,0,0,0,1,0],coordinateSpace:"camera_pixels_native",sourceFrameId:"ar_frame_time_bits:"+String(t.bitPattern,radix:16))
        return (f,.init(data:Data([0xff,0xd8,0xff,0xd9]),metadata:m))
    }
    private func base() throws -> URL {
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:true)
        addTeardownBlock { try? FileManager.default.removeItem(at:url) }; return url
    }
    func testReopeningSameTreeStartsAtOneAndLeavesEarlierRawEvidenceIntact() throws {
        let root = try base().appendingPathComponent(DBHDistanceSeries.directoryName)
        let old = try DBHDistanceSeries.start(tree:"same-tree",tape:"18",full:true,includeHeight:false)
        let (depth,photo) = inputs()
        _ = try old.save(station:1,frame:depth,photo:photo,size:size,observation:nil,inferenceRan:true,root:root)
        XCTAssertEqual(old.next(in:root),2)
        let names = ["station.json","image_shutter.jpg","input_shutter.f32"]
        let original = try names.map { try Data(contentsOf:old.folder(root).appendingPathComponent("1m/"+$0)) }

        let next = try DBHDistanceSeries.start(tree:"same-tree",full:false,includeHeight:false)
        XCTAssertNotEqual(old.id,next.id)
        XCTAssertEqual(next.next(in:root),1)
        XCTAssertNil(next.tapeCM);XCTAssertEqual(next.includeHeight,false)
        _ = try next.save(station:1,frame:depth,photo:photo,size:size,observation:nil,inferenceRan:true,root:root)
        XCTAssertEqual(Set(try DistanceValidationLog.list(root).map(\.id)),
                       Set([old.id.uuidString.lowercased(),next.id.uuidString.lowercased()]))
        XCTAssertEqual(try names.map { try Data(contentsOf:old.folder(root).appendingPathComponent("1m/"+$0)) },original)
    }
    func testFieldLogLateReferencesAndExportPreserveStationEvidence() throws {
        let base=try base(),root=base.appendingPathComponent(DBHDistanceSeries.directoryName)
        let s=try DBHDistanceSeries(treeID:"Tree,17")
        let old=try JSONDecoder().decode(DBHDistanceSeries.self,from:Data("""
            {"id":"F29BD1B4-15F3-41F5-817F-282DEFB51D54","treeID":"Tree,17","referenceCM":45.3}
            """.utf8))
        let (f,p)=inputs()
        for x in [s,old] {_=try x.save(station:1,frame:f,photo:p,size:size,observation:nil,inferenceRan:true,root:root)}
        let first=try XCTUnwrap(DistanceValidationLog.list(root).first{$0.id==s.id.uuidString.lowercased()})
        XCTAssertNil(first.tape);XCTAssertNil(first.caliper);XCTAssertEqual(first.stations.count,1)
        let mf=s.folder(root).appendingPathComponent("1m/station.json"), bytes=try Data(contentsOf:mf)
        XCTAssertNil(first.clinometerHeightM);XCTAssertNil(first.laserHeightM)
        try DistanceValidationLog.update(first,tape:"12,3",caliper:"11.9",root:root,
                                         clinometer:"30,25",laser:"31.5")
        XCTAssertThrowsError(try DistanceValidationLog.update(first,tape:"222",caliper:"",root:root))
        for n in 2...5 {_=try s.save(station:n,frame:f,photo:p,size:size,observation:nil,inferenceRan:true,root:root)}
        let trees=try DistanceValidationLog.list(root);XCTAssertEqual(trees.count,2)
        let saved=try XCTUnwrap(trees.first{$0.id==first.id}), legacy=try XCTUnwrap(trees.first{$0.id != first.id})
        XCTAssertEqual(saved.stations.count,5);XCTAssertEqual(saved.tape,12.3);XCTAssertEqual(saved.caliper,11.9)
        XCTAssertEqual(saved.clinometerHeightM,30.25);XCTAssertEqual(saved.laserHeightM,31.5)
        XCTAssertEqual(legacy.legacy,45.3);XCTAssertNil(legacy.tape);XCTAssertNil(legacy.caliper)
        XCTAssertNil(legacy.clinometerHeightM);XCTAssertNil(legacy.laserHeightM)
        let out=try FieldStudyExport.build(archive:FieldStudyArchive(root:base.appendingPathComponent("study")),
            rawRoot:base.appendingPathComponent("raw"),results:[],outputDirectory:base.appendingPathComponent("out"),
            applicationDirectories:[(DBHDistanceSeries.directoryName,root)])
        let zip=try Data(contentsOf:out.url), entry=try XCTUnwrap(ZipReader.entries(in:zip).first{$0.name=="dbh_distance_validation.csv"})
        let csv=String(decoding:try ZipReader.extract(entry,from:zip),as:UTF8.self)
        XCTAssertEqual(csv.components(separatedBy:"\"12.3\",\"11.9\"").count-1,5)
        XCTAssertTrue(csv.contains("clinometer_height_m,laser_height_m"))
        XCTAssertEqual(csv.components(separatedBy:"\"30.25\",\"31.5\"").count-1,5)
        XCTAssertEqual(csv.components(separatedBy:"\"not_captured\"").count-1,4)
        XCTAssertTrue(csv.contains("\"Tree,17\""));XCTAssertEqual(try Data(contentsOf:mf),bytes)
        try DistanceValidationLog.update(saved,tape:"",caliper:"11.8",root:root)
        XCTAssertNil(try DistanceValidationLog.list(root).first{$0.id==first.id}?.tape)
    }
    func testCaptureTimeReferencesCanBeClearedWithoutRestoringOldValues() throws {
        let root=try base().appendingPathComponent("validation"),(f,p)=inputs()
        let s=try DBHDistanceSeries.start(tree:"Tree1",tape:"25.5",caliper:"24.3",full:false,includeHeight:false,
                                                  clinometer:"100",laser:"125",heightInFeet:true)
        _=try s.save(station:1,frame:f,photo:p,size:size,observation:nil,inferenceRan:true,root:root)
        let original=try XCTUnwrap(DistanceValidationLog.list(root).first)
        XCTAssertEqual(original.tape,25.5);XCTAssertEqual(original.caliper,24.3)
        XCTAssertEqual(try XCTUnwrap(original.clinometerHeightM),30.48,accuracy:0.00001)
        XCTAssertEqual(try XCTUnwrap(original.laserHeightM),38.1,accuracy:0.00001)
        XCTAssertEqual(Double(DistanceValidationLog.heightInput(original.clinometerHeightM,inFeet:true)),100)
        XCTAssertThrowsError(try DistanceValidationLog.update(original,tape:"NaN",caliper:"",root:root))
        XCTAssertThrowsError(try DistanceValidationLog.update(original,tape:"",caliper:"",root:root,laser:"0"))
        // A diameter-only edit from an older build has no height override.
        let oldEdit = """
            {"session_id":"\(original.id)","tree_id":"Tree1","revision":"\(UUID().uuidString)"}
            """
        try Data(oldEdit.utf8).write(to:s.folder(root).appendingPathComponent("references.json"))
        let old = try XCTUnwrap(DistanceValidationLog.list(root).first)
        XCTAssertEqual(old.clinometerHeightM,original.clinometerHeightM)
        try DistanceValidationLog.update(old,tape:"",caliper:"",root:root,clinometer:"")
        _=try s.save(station:2,frame:f,photo:p,size:size,observation:nil,inferenceRan:true,root:root)
        let edited=try XCTUnwrap(DistanceValidationLog.list(root).first)
        XCTAssertNil(edited.tape);XCTAssertNil(edited.caliper);XCTAssertNotNil(edited.revision)
        XCTAssertNil(edited.clinometerHeightM);XCTAssertEqual(edited.laserHeightM,original.laserHeightM)
        XCTAssertNil(edited.issue);XCTAssertEqual(edited.stations.count,2)
    }
    func testFiveMissesAdvanceAndExportWithOriginalBytes() throws {
        let base=try base(),root=base.appendingPathComponent(DBHDistanceSeries.directoryName)
        let series=try DBHDistanceSeries(treeID:"test-tree",referenceCM:17)
        let (f,photo)=inputs(5.01)
        for station in 1...5 {
            XCTAssertNil(try series.save(station:station,frame:f,photo:photo,size:size,observation:nil,inferenceRan:true,root:root))
            XCTAssertThrowsError(try series.save(station:station,frame:f,photo:photo,size:size,observation:nil,inferenceRan:true,root:root))
            XCTAssertEqual(series.next(in:root),station==5 ? nil : station+1)
        }
        let output=try FieldStudyExport.build(archive:FieldStudyArchive(root:base.appendingPathComponent("field")),
            rawRoot:base.appendingPathComponent("empty"),results:[],outputDirectory:base.appendingPathComponent("exports"),
            applicationDirectories:[(DBHDistanceSeries.directoryName,root)])
        let zip=try Data(contentsOf:output.url),entries=try Common.ZipReader.entries(in:zip)
        var ids=Set<String>()
        for n in 1...5 {
            let prefix="application/\(DBHDistanceSeries.directoryName)/\(series.id.uuidString.lowercased())/\(n)m/"
            func read(_ name:String)throws->Data { try Common.ZipReader.extract(XCTUnwrap(entries.first{$0.name==prefix+name}),from:zip) }
            let m=try XCTUnwrap(JSONSerialization.jsonObject(with:read("station.json")) as? [String:Any])
            XCTAssertTrue(m["auto_dbh_cm"] is NSNull);XCTAssertEqual(m["target_distance_m"] as? Int,n)
            XCTAssertEqual(m["sensor_center_distance_m"] as? Double,Double(Float(5.01)));XCTAssertEqual(m["tree_id"] as? String,"test-tree")
            XCTAssertTrue(ids.insert(try XCTUnwrap(m["measurement_id"] as? String)).inserted)
            XCTAssertEqual(try read("image_shutter.jpg"),photo.data)
            XCTAssertEqual(try read("input_shutter.conf"),Data(f.confidence))
            XCTAssertEqual(try read("input_shutter.f32"),f.depth.withUnsafeBytes { Data($0) })
        }
    }
    func testIntegratedTreeRequiresFiveStationsAndOneTrackedHeight() throws {
        let root=try base().appendingPathComponent("validation")
        let s=try DBHDistanceSeries(treeID:"walk-A",referenceCM:25,includeHeight:true)
        let (f,photo)=inputs()
        let height=HeightResult(heightM:14,dHm:10,alphaTopRad:0.85,alphaBaseRad:-0.12,sigmaHm:0.3,
                                confidence:.green,method:.vioWalkoffTangent,rejectionReason:nil)
        let id=UUID().uuidString
        let labels=["1 m · 3 ft 3 in","2 m · 6 ft 7 in","3 m · 9 ft 10 in","4 m · 13 ft 1 in","5 m · 16 ft 4 in"]
        for n in 1...5 {
            XCTAssertFalse(s.heightSaved(in:root));XCTAssertThrowsError(try s.saveHeight(height,measurementID:id,photo:nil,root:root))
            XCTAssertEqual(DBHDistanceSeries.mark(n),labels[n-1])
            XCTAssertNil(try s.save(station:n,frame:f,photo:photo,size:size,observation:nil,inferenceRan:true,root:root))
        }
        let restored=try JSONDecoder().decode(DBHDistanceSeries.self,from:JSONEncoder().encode(s))
        XCTAssertTrue(restored.includeHeight==true);XCTAssertNil(restored.next(in:root))
        try restored.saveHeight(height,measurementID:id,photo:nil,root:root)
        XCTAssertTrue(restored.heightSaved(in:root));XCTAssertThrowsError(try s.saveHeight(height,measurementID:id,photo:nil,root:root))
        let row=try XCTUnwrap(JSONSerialization.jsonObject(with:Data(contentsOf:s.folder(root).appendingPathComponent("height.json"))) as? [String:Any])
        XCTAssertEqual(row["measurement_id"] as? String,id);XCTAssertEqual(row["height_m"] as? Double,14)
        XCTAssertEqual(row["tree_id"] as? String,"walk-A")
        let out=try FieldStudyExport.build(archive:FieldStudyArchive(root:root.deletingLastPathComponent().appendingPathComponent("field")),
            rawRoot:root.deletingLastPathComponent().appendingPathComponent("raw"),results:[],
            outputDirectory:root.deletingLastPathComponent().appendingPathComponent("export"),applicationDirectories:[(DBHDistanceSeries.directoryName,root)])
        let zip=try Data(contentsOf:out.url)
        XCTAssertTrue(try Common.ZipReader.entries(in:zip).contains{$0.name=="application/\(DBHDistanceSeries.directoryName)/\(s.id.uuidString.lowercased())/height.json"})
        var legacy=try XCTUnwrap(JSONSerialization.jsonObject(with:JSONEncoder().encode(s)) as? [String:Any])
        legacy.removeValue(forKey:"includeHeight")
        XCTAssertNil(try JSONDecoder().decode(DBHDistanceSeries.self,from:JSONSerialization.data(withJSONObject:legacy)).includeHeight)
    }
    func testMatchingGuideUsesSameEstimatorAndMissingInputsCannotAdvance() throws {
        let root=try base().appendingPathComponent("stations"),s=try DBHDistanceSeries(treeID:"test",referenceCM:19)
        let (f,photo)=inputs()
        var wrong=photo;wrong.metadata.sourceFrameId="another-frame"
        XCTAssertThrowsError(try s.save(station:1,frame:f,photo:wrong,size:size,observation:nil,inferenceRan:false,root:root))
        XCTAssertEqual(s.next(in:root),1)
        let guide=StemExtent(leftFraction:0.25,rightFraction:0.75,score:0.9,maskPixels:20)
        let observation=LiveStemObservation(extent:nil,mask:.init(width:10,height:10,runs:[.init(row:5,start:2,end:8)]),guideExtent:guide)
        let geometry=try XCTUnwrap(DBHEstimator.bracketDepthGeometry(frame:f,leftFraction:0.25,rightFraction:0.75,viewSize:size))
        let expected=try XCTUnwrap(DBHEstimator.bracketChordEstimate(frames:[f],guideAxis:geometry.axis,leftFraction:geometry.left,rightFraction:geometry.right,calibration:.identity))
        XCTAssertEqual(try s.save(station:1,frame:f,photo:photo,size:size,observation:observation,inferenceRan:true,root:root),Double(expected.diameterCm))
        let (far,image)=inputs(5.01)
        XCTAssertNil(try s.save(station:2,frame:far,photo:image,size:size,observation:observation,inferenceRan:true,root:root))
    }

    func testFieldLogDeletionKeepsOriginalCaptureAndExcludesOnlySelectedSeries() throws {
        let base = try base(), root = base.appendingPathComponent(DBHDistanceSeries.directoryName)
        let removed = try DBHDistanceSeries(treeID: "Synthetic tree A")
        let kept = try DBHDistanceSeries(treeID: "Synthetic tree B")
        let (frame, photo) = inputs()
        for series in [removed, kept] {
            _ = try series.save(station: 1, frame: frame, photo: photo, size: size,
                                observation: nil, inferenceRan: true, root: root)
        }
        let records = try DistanceValidationLog.list(root)
        let first = try XCTUnwrap(records.first { $0.treeID == removed.treeID })
        let second = try XCTUnwrap(records.first { $0.treeID == kept.treeID })
        let station = removed.folder(root).appendingPathComponent("1m")
        let files = try FileManager.default.contentsOfDirectory(at: station, includingPropertiesForKeys: nil)
        let before = try files.map { try Data(contentsOf: $0) }
        try DistanceValidationLog.update(second, tape: "17", caliper: "", root: root)
        XCTAssertThrowsError(try DistanceValidationLog.delete([first, second], root: root))
        XCTAssertEqual(try DistanceValidationLog.list(root).count, 2)
        try DistanceValidationLog.delete([first], root: root)
        let remaining = try DistanceValidationLog.list(root)
        XCTAssertEqual(remaining.map(\.id), [second.id])
        XCTAssertFalse(DistanceValidationLog.csv(remaining).contains(first.id))
        XCTAssertThrowsError(try DistanceValidationLog.update(first, tape: "17", caliper: "", root: root))
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        let export = try FieldStudyExport.build(archive: FieldStudyArchive(root: base.appendingPathComponent("study")),
            rawRoot: base.appendingPathComponent("raw"), results: [], outputDirectory: base.appendingPathComponent("export"),
            applicationDirectories: [(DBHDistanceSeries.directoryName, root)])
        XCTAssertTrue(export.report.integrityPassed)
    }

    func testIncompleteStationIsReportedAndOnlyThatStationIsRetaken() throws {
        let base=try base(), root=base.appendingPathComponent(DBHDistanceSeries.directoryName)
        let s=try DBHDistanceSeries(treeID:"integrity-test",referenceCM:20)
        // A genuine grid with no usable depths must still be kept.
        let (f,p)=inputs(0)
        let guide=StemExtent(leftFraction:0.25,rightFraction:0.75,score:0.9,maskPixels:20)
        let found=LiveStemObservation(extent:nil,mask:.init(width:10,height:10,runs:[.init(row:5,start:2,end:8)]),guideExtent:guide)
        func save(_ n:Int)throws { XCTAssertNil(try s.save(station:n,frame:f,photo:p,size:size,observation:found,inferenceRan:true,root:root)) }
        func report()throws->FieldStudyExportReport {
            try FieldStudyExport.build(archive:FieldStudyArchive(root:base.appendingPathComponent("study")),
                rawRoot:base.appendingPathComponent("raw"),results:[],outputDirectory:base.appendingPathComponent("export"),
                applicationDirectories:[(DBHDistanceSeries.directoryName,root)]).report
        }
        try save(1);XCTAssertTrue(try report().integrityPassed) // a legitimate early stop
        try save(2);try save(3)
        let dir=s.folder(root).appendingPathComponent("2m")
        let third=s.folder(root).appendingPathComponent("3m/station.json"), originalThird=try Data(contentsOf:third)
        let first=s.folder(root).appendingPathComponent("1m/station.json"), originalFirst=try Data(contentsOf:first)
        let meta=try XCTUnwrap(JSONSerialization.jsonObject(with:originalFirst) as? [String:Any])
        XCTAssertEqual(meta["auto_status"] as? String,"depth_not_qualified");XCTAssertTrue(meta["auto_dbh_cm"] is NSNull)
        for name in ["image_shutter.jpg","input_shutter.f32","input_shutter.conf","station.json"] {
            let file=dir.appendingPathComponent(name), data=try Data(contentsOf:file)
            try FileManager.default.removeItem(at:file)
            XCTAssertEqual(s.next(in:root),2)
            XCTAssertTrue(try XCTUnwrap(report().distanceWarning).contains("2m/"+name))
            try data.write(to:file)
        }
        let jpg=dir.appendingPathComponent("image_shutter.jpg"),original=try Data(contentsOf:jpg)
        var damaged=original;damaged[0] ^= 0xff;try damaged.write(to:jpg)
        XCTAssertFalse(try report().integrityPassed)
        XCTAssertEqual(s.next(in:root),2)
        let wrong=inputs(1).1;var mismatch=wrong;mismatch.metadata.sourceFrameId="mismatch"
        XCTAssertThrowsError(try s.save(station:2,frame:f,photo:mismatch,size:size,observation:nil,inferenceRan:false,root:root))
        XCTAssertEqual(try Data(contentsOf:jpg),damaged)
        try save(2)
        XCTAssertEqual(s.next(in:root),4);XCTAssertTrue(try report().integrityPassed)
        XCTAssertEqual(try Data(contentsOf:first),originalFirst);XCTAssertEqual(try Data(contentsOf:third),originalThird)
        let recovery=base.appendingPathComponent("dbh-distance-recovery/"+s.id.uuidString.lowercased())
        let old=try XCTUnwrap(FileManager.default.contentsOfDirectory(at:recovery,includingPropertiesForKeys:nil).first)
        XCTAssertEqual(try Data(contentsOf:old.appendingPathComponent("image_shutter.jpg")),damaged)
        try FileManager.default.removeItem(at:dir)
        XCTAssertTrue(try XCTUnwrap(report().distanceWarning).contains("2m/station.json"))
    }
}
