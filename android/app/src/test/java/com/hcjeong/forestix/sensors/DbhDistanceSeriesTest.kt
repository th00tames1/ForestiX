package com.hcjeong.forestix.sensors

import com.hcjeong.forestix.data.fieldstudy.FieldStudyArchive
import com.hcjeong.forestix.data.fieldstudy.FieldStudyExport
import com.hcjeong.forestix.data.fieldstudy.DistanceValidationLog
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.UUID
import java.util.zip.ZipFile
import kotlin.math.*

class DbhDistanceSeriesTest {
    @Test fun measureToggleAndFreshRouting(){
        for(dev in listOf(false,true))for(enabled in listOf(false,true))
            assertEquals(dev && enabled,DbhDistanceSeries.fromMeasure(dev,enabled))
        for(full in listOf(false,true))for(height in listOf(false,true)){
            val s=DbhDistanceSeries.start(" A ","18,5",full,height,"17")
            assertEquals("A",s.treeID);assertNull(s.referenceCM);assertEquals(18.5,s.tapeCM!!,0.0);assertEquals(17.0,s.caliperCM!!,0.0);assertEquals(full || height,s.includeHeight)
            val next=DbhDistanceSeries.start("B","",!full,!height)
            assertNotEquals(s.id,next.id);assertEquals("B",next.treeID);assertNull(next.tapeCM)
        }
        assertNull(DbhDistanceSeries.start("A","",true,true).tapeCM)
        assertTrue(runCatching{DbhDistanceSeries.start(" ","",true,true)}.isFailure)
        assertTrue(runCatching{DbhDistanceSeries.start("A","-1",true,true)}.isFailure)
    }
    @get:Rule val tmp=TemporaryFolder()
    private val w=160; private val h=40; private val focal=180.0
    private val radius=.075; private val z=1.2; private val start=12_000_000_000L
    private val edge=focal*radius/sqrt(z*z-radius*radius)
    private val guide=StemExtent((80-edge)/w,(80+edge)/w,.9f,20)
    private val found=LiveStemObservation(null,LiveStemMask(10,10,listOf(LiveStemMask.Run(5,4,6))),guide)
    private val jpeg=byteArrayOf(0xff.toByte(),0xd8.toByte(),0xff.toByte(),0xd9.toByte())
    private fun frame(t:Long,includeRaw:Boolean=true):ArDepthFrame {
        val mm=ShortArray(w*h){i->
            val ray=(i%w-80)/focal;val a=1+ray*ray;val d=z*z-a*(z*z-radius*radius)
            if(d<0)0 else (((z-sqrt(d))/a)*1000).roundToInt().toShort()
        }
        return ArDepthFrame(w,h,FloatArray(w*h){2f},ByteArray(w*h){2},focal,focal,80.0,20.0,
            FloatArray(16){if(it%5==0)1f else 0f},depthFromViewAffine=floatArrayOf(1f,0f,0f,0f,1f,0f),
            frameTimestampNanos=t,rawDepthEvidence=if(includeRaw)DbhRawDepthEvidence(w,h,mm,ByteArray(w*h){(-1).toByte()},t,t,t) else null,
            depthInputPolicy=DbhMeasurementDepth.RAW_RAY)
    }
    private fun photo(f:ArDepthFrame)=RawCameraJPEG(jpeg, RawCapturedImage("reference",null,w,h,
        f.frameTimestampNanos/1e9,null,"synthetic",listOf(focal,0.0,0.0,0.0,focal,0.0,80.0,20.0,1.0),
        List(16){if(it%5==0)1.0 else 0.0},listOf(1.0,0.0,0.0,0.0,1.0,0.0),sourceFrameId="arcore_frame_ns:${f.frameTimestampNanos}"))

    @Test fun reopeningSameTreeStartsAtOneAndLeavesEarlierRawEvidenceIntact(){
        val root=File(tmp.root,DbhDistanceSeries.DIRECTORY)
        val old=DbhDistanceSeries.start("same-tree","18",true,false)
        val f=frame(start);val p=photo(f)
        old.save(root,1,f,p,w,h,null,true,emptyList())
        assertEquals(2,old.next(root))
        val files=listOf("station.json","image_shutter.jpg","aux_raw_shutter.u16").map{File(root,"${old.id}/1m/$it")}
        val original=files.map{it.readBytes()}

        val next=DbhDistanceSeries.start("same-tree","",false,false)
        assertNotEquals(old.id,next.id);assertEquals(1,next.next(root))
        assertNull(next.tapeCM);assertFalse(next.includeHeight)
        next.save(root,1,f,p,w,h,null,true,emptyList())
        assertEquals(setOf(old.id.toString(),next.id.toString()),DistanceValidationLog.list(root).map{it.id}.toSet())
        files.zip(original).forEach{(file,bytes)->assertArrayEquals(bytes,file.readBytes())}
    }

    @Test fun fieldLogLateReferencesAndExportPreserveStationEvidence(){
        val root=File(tmp.root,DbhDistanceSeries.DIRECTORY)
        val s=DbhDistanceSeries.start("Tree,17","",false,false)
        val old=DbhDistanceSeries(UUID.fromString("f29bd1b4-15f3-41f5-817f-282defb51d54"),"Tree,17",45.3)
        val f=frame(start);val p=photo(f)
        for(x in listOf(s,old))x.save(root,1,f,p,w,h,null,true,emptyList())
        val first=DistanceValidationLog.list(root).single{it.id==s.id.toString()}
        assertNull(first.tape);assertNull(first.caliper);assertEquals(1,first.stations.size)
        val mf=File(root,"${s.id}/1m/station.json");val bytes=mf.readBytes()
        assertNull(first.clinometerHeightM);assertNull(first.laserHeightM)
        DistanceValidationLog.update(first,"12,3","11.9",root,clinometer="30,25",laser="31.5")
        assertTrue(runCatching{DistanceValidationLog.update(first,"222","",root)}.isFailure)
        for(n in 2..5)s.save(root,n,f,p,w,h,null,true,emptyList())
        val trees=DistanceValidationLog.list(root);assertEquals(2,trees.size)
        val saved=trees.single{it.id==first.id};val legacy=trees.single{it.id!=first.id}
        assertEquals(5,saved.stations.size);assertEquals(12.3,saved.tape!!,0.0);assertEquals(11.9,saved.caliper!!,0.0)
        assertEquals(30.25,saved.clinometerHeightM!!,0.0);assertEquals(31.5,saved.laserHeightM!!,0.0)
        assertEquals(45.3,legacy.legacy!!,0.0);assertNull(legacy.tape);assertNull(legacy.caliper)
        assertNull(legacy.clinometerHeightM);assertNull(legacy.laserHeightM)
        val out=FieldStudyExport.build(FieldStudyArchive(File(tmp.root,"study")),File(tmp.root,"raw"),emptyList(),
            outputDirectory=File(tmp.root,"out"),applicationDirectories=listOf(DbhDistanceSeries.DIRECTORY to root))
        ZipFile(out.file).use{z->val csv=z.getInputStream(z.getEntry("dbh_distance_validation.csv")).bufferedReader().use{it.readText()}
            assertEquals(5,csv.lines().count{it.contains("\"12.3\",\"11.9\"")});assertEquals(4,csv.lines().count{it.contains("\"not_captured\"")})
            assertTrue(csv.contains("\"Tree,17\""))
            assertTrue(csv.contains("clinometer_height_m,laser_height_m"))
            assertEquals(5,csv.lines().count{it.contains("\"30.25\",\"31.5\"")})}
        assertArrayEquals(bytes,mf.readBytes())
        DistanceValidationLog.update(saved,"","11.8",root);assertNull(DistanceValidationLog.list(root).single{it.id==first.id}.tape)
    }
    @Test fun captureTimeReferencesCanBeClearedWithoutRestoringOldValues(){
        val root=File(tmp.root,"validation");val f=frame(start);val p=photo(f)
        val s=DbhDistanceSeries.start("Tree1","25.5",false,false,"24.3",
            clinometer="100",laser="125",heightInFeet=true)
        s.save(root,1,f,p,w,h,null,true,emptyList())
        val original=DistanceValidationLog.list(root).single()
        assertEquals(25.5,original.tape!!,0.0);assertEquals(24.3,original.caliper!!,0.0)
        assertEquals(30.48,original.clinometerHeightM!!,0.00001)
        assertEquals(38.1,original.laserHeightM!!,0.00001)
        assertEquals(100.0,DistanceValidationLog.heightInput(original.clinometerHeightM,true).toDouble(),0.00001)
        assertTrue(runCatching{DistanceValidationLog.update(original,"NaN","",root)}.isFailure)
        assertTrue(runCatching{DistanceValidationLog.update(original,"","",root,laser="0")}.isFailure)
        // A diameter-only edit from an older build has no height override.
        File(root,"${s.id}/references.json").writeText(
            """{"session_id":"${s.id}","tree_id":"Tree1","revision":"${UUID.randomUUID()}"}""")
        val old=DistanceValidationLog.list(root).single()
        assertEquals(original.clinometerHeightM,old.clinometerHeightM)
        DistanceValidationLog.update(old,"","",root,clinometer="")
        s.save(root,2,f,p,w,h,null,true,emptyList())
        val edited=DistanceValidationLog.list(root).single()
        assertNull(edited.clinometerHeightM);assertEquals(original.laserHeightM,edited.laserHeightM)
        assertNull(edited.tape);assertNull(edited.caliper);assertNotNull(edited.revision);assertNull(edited.issue);assertEquals(2,edited.stations.size)
    }
    @Test fun allFiveMissesAreNullAdvanceOnceAndExportRealInputs(){
        val root=File(tmp.root,DbhDistanceSeries.DIRECTORY)
        val s=DbhDistanceSeries(UUID.randomUUID(),"tree-A",15.0)
        val f=frame(start);val rgb=photo(f)
        for(n in 1..5){
            assertNull(s.save(root,n,f,rgb,w,h,null,n!=3, emptyList()))
            assertTrue(runCatching{s.save(root,n,f,rgb,w,h,null,true, emptyList())}.isFailure)
            assertEquals(if(n==5)null else n+1,s.next(root))
        }
        val a=FieldStudyExport.build(FieldStudyArchive(File(tmp.root,"study")),File(tmp.root,"regular-raw"), emptyList(),
            outputDirectory=File(tmp.root,"export"),applicationDirectories=listOf(DbhDistanceSeries.DIRECTORY to root))
        val raw=f.rawDepthEvidence!!
        val bytes=ByteBuffer.allocate(2*raw.millimeters.size).order(ByteOrder.LITTLE_ENDIAN)
        raw.millimeters.forEach{bytes.putShort(it)}
        val ids=mutableSetOf<String>()
        ZipFile(a.file).use{zip->
            for(n in 1..5){
                val prefix="application/${DbhDistanceSeries.DIRECTORY}/${s.id}/${n}m/"
                fun read(name:String)=zip.getInputStream(zip.getEntry(prefix+name)).use{it.readBytes()}
                val m=Json.parseToJsonElement(read("station.json").decodeToString()).jsonObject
                assertEquals(JsonNull,m["auto_dbh_cm"]);assertEquals(n,m.getValue("target_distance_m").jsonPrimitive.int)
                assertEquals(n!=3,m.getValue("inference_ran").jsonPrimitive.boolean)
                assertTrue(ids.add(m.getValue("measurement_id").jsonPrimitive.content))
                assertArrayEquals(jpeg,read("image_shutter.jpg"));assertArrayEquals(f.confidence,read("input_shutter.conf"))
                assertArrayEquals(bytes.array(),read("aux_raw_shutter.u16"));assertArrayEquals(raw.confidence,read("aux_raw_shutter.conf.u8"))
            }
        }
    }
    @Test fun combinedTreeRequiresFiveStationsAndOneTrackedHeight(){
        val root=File(tmp.root,"walk")
        val s=DbhDistanceSeries(UUID.randomUUID(),"walk-A",25.0,true);val f=frame(start)
        val height=HeightEstimator.estimate(0f,0f,10f,0f,.85f,-.12f)
        val id=UUID.randomUUID().toString()
        val labels=listOf("1 m · 3 ft 3 in","2 m · 6 ft 7 in","3 m · 9 ft 10 in","4 m · 13 ft 1 in","5 m · 16 ft 4 in")
        for(n in 1..5){
            assertFalse(s.heightSaved(root));assertTrue(runCatching{s.saveHeight(root,height,id,null)}.isFailure)
            assertEquals(labels[n-1],DbhDistanceSeries.mark(n));assertNull(s.save(root,n,f,photo(f),w,h,null,true,emptyList()))
        }
        assertTrue(runCatching{s.copy(includeHeight=false).saveHeight(root,height,id,null)}.isFailure)
        assertTrue(runCatching{s.saveHeight(root,height.copy(method=HeightMethod.MANUAL_ENTRY),id,null)}.isFailure)
        s.copy().saveHeight(root,height,id,null)
        assertTrue(s.heightSaved(root));assertTrue(runCatching{s.saveHeight(root,height,id,null)}.isFailure)
        val row=Json.parseToJsonElement(File(root,"${s.id}/height.json").readText()).jsonObject
        assertEquals(id,row.getValue("measurement_id").jsonPrimitive.content)
        assertEquals(10*(tan(.85)-tan(-.12)),row.getValue("height_m").jsonPrimitive.double,0.001)
        assertEquals("walk-A",row.getValue("tree_id").jsonPrimitive.content)
        val out=FieldStudyExport.build(FieldStudyArchive(File(tmp.root,"study")),File(tmp.root,"raw"), emptyList(),
            outputDirectory=File(tmp.root,"export"),applicationDirectories=listOf(DbhDistanceSeries.DIRECTORY to root))
        ZipFile(out.file).use{assertNotNull(it.getEntry("application/${DbhDistanceSeries.DIRECTORY}/${s.id}/height.json"))}
    }
    @Test fun rejectsMissingPairsAndCalculatesOnlyOnQualifiedShutter(){
        val root=File(tmp.root,"stations");val s=DbhDistanceSeries(UUID.randomUUID(),"A",15.0)
        val prev=frame(start);val f=frame(start+150_000_000);val rgb=photo(f)
        assertTrue(runCatching{s.save(root,1,f,photo(prev),w,h,found,true,listOf(prev))}.isFailure)
        assertTrue(runCatching{s.save(root,1,frame(f.frameTimestampNanos,false),rgb,w,h,found,true,listOf(prev))}.isFailure)
        assertEquals(1,s.next(root))
        assertNull(s.save(root,1,f,rgb,w,h,found,true,listOf(f)))
        val got=s.save(root,2,f,rgb,w,h,found,true,listOf(prev))
        assertNotNull(got);assertEquals(15.0,got!!,0.6)
    }

    @Test fun incompleteStationIsFlaggedAndOnlyThatStationIsRetaken(){
        val root=File(tmp.root,DbhDistanceSeries.DIRECTORY);val s=DbhDistanceSeries(UUID.randomUUID(),"integrity-test",20.0)
        val f=frame(start);val raw=requireNotNull(f.rawDepthEvidence);raw.millimeters.fill(0);raw.confidence.fill(0)
        val p=photo(f)
        fun save(n:Int)=assertNull(s.save(root,n,f,p,w,h,found,true,emptyList()))
        fun report()=FieldStudyExport.build(FieldStudyArchive(File(tmp.root,"study")),File(tmp.root,"raw"),emptyList(),
            outputDirectory=File(tmp.root,"export"),applicationDirectories=listOf(DbhDistanceSeries.DIRECTORY to root)).report
        save(1);assertTrue(report().integrityPassed);save(2);save(3)
        val dir=File(root,"${s.id}/2m");val first=File(root,"${s.id}/1m/station.json");val third=File(root,"${s.id}/3m/station.json")
        val old1=first.readBytes();val old3=third.readBytes()
        val meta=Json.parseToJsonElement(old1.decodeToString()).jsonObject
        assertEquals("depth_not_qualified",meta.getValue("auto_status").jsonPrimitive.content);assertEquals(JsonNull,meta["auto_dbh_cm"])
        for(name in listOf("image_shutter.jpg","input_shutter.f32","input_shutter.conf","aux_raw_shutter.u16","aux_raw_shutter.conf.u8","station.json")){
            val file=File(dir,name);val bytes=file.readBytes();assertTrue(file.delete())
            assertEquals(2,s.next(root));assertTrue(report().distanceWarning!!.contains("2m/$name"));file.writeBytes(bytes)
        }
        val jpg=File(dir,"image_shutter.jpg");val damaged=jpg.readBytes().also{it[0]=(it[0].toInt() xor 255).toByte()}
        jpg.writeBytes(damaged);assertFalse(report().integrityPassed);assertEquals(2,s.next(root))
        assertTrue(runCatching{s.save(root,2,frame(start,false),p,w,h,null,true,emptyList())}.isFailure)
        assertArrayEquals(damaged,jpg.readBytes())
        save(2);assertEquals(4,s.next(root));assertTrue(report().integrityPassed)
        assertArrayEquals(old1,first.readBytes());assertArrayEquals(old3,third.readBytes())
        val backup=File(tmp.root,"dbh-distance-recovery/${s.id}").listFiles()!!.single()
        assertArrayEquals(damaged,File(backup,"image_shutter.jpg").readBytes())
        assertTrue(dir.renameTo(File(tmp.root,"missing-for-test")));assertTrue(report().distanceWarning!!.contains("2m/station.json"))
    }
}
