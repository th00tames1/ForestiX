package com.hcjeong.forestix.sensors

import com.hcjeong.forestix.common.DBHRangeGuidance
import com.hcjeong.forestix.data.fieldstudy.DistanceStationIntegrity
import com.hcjeong.forestix.data.fieldstudy.DistanceValidationLog
import kotlinx.serialization.json.*
import java.io.File
import java.util.UUID

/** Each station is published by one same-volume directory rename. Only the
 * committed tree is exported; private staging is never counted as progress. */
data class DbhDistanceSeries(val id:UUID,val treeID:String,val referenceCM:Double?=null,val includeHeight:Boolean=false,
    val tapeCM:Double?=null,val caliperCM:Double?=null,val clinometerHeightM:Double?=null,val laserHeightM:Double?=null) {
    init { require(treeID.isNotBlank()){"Enter a tree ID."}
        require(listOfNotNull(referenceCM,tapeCM,caliperCM,clinometerHeightM,laserHeightM).all{it.isFinite() && it>0}) }
    companion object {
        const val DIRECTORY=DistanceStationIntegrity.DIRECTORY
        private val commitLock=Any()
        const val HEIGHT_PREF="includeHeight"
        const val MODE_PREF="fromMeasure"
        fun fromMeasure(developer:Boolean,enabled:Boolean)=developer && enabled
        fun decodeSession(data:String):DbhDistanceSeries {
            val o=Json.parseToJsonElement(data).jsonObject
            return DbhDistanceSeries(UUID.fromString(o.getValue("id").jsonPrimitive.content),
                o.getValue("tree").jsonPrimitive.content,o["cm"]?.takeUnless{it==JsonNull}?.jsonPrimitive?.double,
                o["height"]?.jsonPrimitive?.boolean ?: false,o["dtape"]?.takeUnless{it==JsonNull}?.jsonPrimitive?.double,
                o["caliper"]?.takeUnless{it==JsonNull}?.jsonPrimitive?.double,
                o["clinometerHeightM"]?.takeUnless{it==JsonNull}?.jsonPrimitive?.double,
                o["laserHeightM"]?.takeUnless{it==JsonNull}?.jsonPrimitive?.double)
        }
        fun startOrResume(saved:String?,tree:String,tape:String,full:Boolean,includeHeight:Boolean,caliper:String="",
            clinometer:String="",laser:String="",heightInFeet:Boolean=false):DbhDistanceSeries {
            if(saved!=null)return decodeSession(saved)
            return DbhDistanceSeries(UUID.randomUUID(),tree.trim(),null,full || includeHeight,
                DistanceValidationLog.parse(tape),DistanceValidationLog.parse(caliper),
                DistanceValidationLog.parseHeight(clinometer,heightInFeet),DistanceValidationLog.parseHeight(laser,heightInFeet))
        }
        fun tapeInches(station:Int)=listOf(39,79,118,157,196)[station-1]
        fun mark(station:Int):String { val i=tapeInches(station); return "$station m · ${i/12} ft ${i%12} in" }
        fun centreDistance(frame:ArDepthFrame,w:Int,h:Int):Double? {
            val p=frame.viewToDepth(w/2f,h/2f)?:return null
            val raw=frame.rawDepthEvidence?:return null
            if(raw.width!=frame.width || raw.height!=frame.height || !DbhMeasurementDepth.currentProjection(raw))return null
            return DBHRangeGuidance.median(p.first,p.second,raw.width,raw.height){x,y->
                val i=y*raw.width+x
                if((raw.confidence[i].toInt() and 255)>=DbhMeasurementDepth.MIN_CONFIDENCE)
                    (raw.millimeters[i].toInt() and 65535)/1000f else 0f
            }?.toDouble()
        }
    }
    fun encodeSession()=buildJsonObject{put("id",id.toString());put("tree",treeID);put("cm",JsonPrimitive(referenceCM))
        put("dtape",JsonPrimitive(tapeCM));put("caliper",JsonPrimitive(caliperCM));put("height",includeHeight)
        put("clinometerHeightM",JsonPrimitive(clinometerHeightM));put("laserHeightM",JsonPrimitive(laserHeightM))}.toString()
    fun next(root:File,startingAt:Int=1):Int?=(startingAt..5).firstOrNull{
        DistanceStationIntegrity.problem(File(root,"$id/${it}m"),id.toString(),it,treeID)!=null
    }
    fun heightSaved(root:File)=File(root,"$id/height.json").isFile
    fun saveHeight(root:File,r:HeightResult,measurementID:String,photo:String?){
        require(includeHeight && next(root)==null && HeightEstimator.canAccept(r) &&
            r.method==HeightMethod.VIO_WALKOFF_TANGENT && !heightSaved(root))
        UUID.fromString(measurementID)
        val meta=buildJsonObject{
            put("schema","dbh_distance_height_v1");put("platform","android");put("tree_id",treeID)
            put("session_id",id.toString());put("measurement_id",measurementID);put("height_m",r.heightM)
            put("horizontal_distance_m",r.dHm);put("base_angle_rad",r.alphaBaseRad);put("top_angle_rad",r.alphaTopRad)
            put("method",r.method.raw);put("sigma_m",JsonPrimitive(r.sigmaHm));put("photo",JsonPrimitive(photo))
            put("recorded_at",java.time.Instant.now().toString())
        }
        val temp=File.createTempFile(".height-",".tmp",root.parentFile)
        try { java.io.FileOutputStream(temp).use{it.write(meta.toString().toByteArray());it.fd.sync()}
            check(temp.renameTo(File(root,"$id/height.json"))){"Height could not be saved"}
        }finally{temp.delete()}
    }
    fun save(root:File,station:Int,frame:ArDepthFrame,photo:RawCameraJPEG,w:Int,h:Int,
             observation:LiveStemObservation?,inferenceRan:Boolean,history:List<ArDepthFrame>):Double? {
        require(DBHSnapshotIdentity.matches(frame,photo.metadata) && photo.data.isNotEmpty() &&
            frame.rawDepthEvidence!=null && w>1 && h>1){"Paired camera photo and Raw Depth required"}
        val guide=observation?.takeIf{it.mask!=null}?.guideExtent?.let{LiveStemMaskPreview.validGuide(it)}
        val geometry=guide?.let{DBHEstimator.bracketDepthGeometry(frame,(it.leftFraction*w).toFloat(),(it.rightFraction*w).toFloat(),h/2f)}
        // Prior depth only passes the existing stability check; the diameter
        // itself comes exclusively from the shutter frame.
        var recorded=frame
        val cm=geometry?.let{g->
            val readiness=DbhDepthReadiness()
            history.filter{it.frameTimestampNanos<frame.frameTimestampNanos &&
                frame.frameTimestampNanos-it.frameTimestampNanos<=DbhDepthReadiness.MAX_OBSERVATION_GAP_NANOS &&
                it.width==frame.width && it.height==frame.height && it.depthFromViewAffine.contentEquals(frame.depthFromViewAffine)}
                .forEach{readiness.observe(it,g.axis,g.leftFraction,g.rightFraction)}
            val gate=readiness.observe(frame,g.axis,g.leftFraction,g.rightFraction)
            recorded=frame.withDepthReadiness(gate)
            if(gate.ready)DBHEstimator.bracketChordEstimate(listOf(recorded),g.axis,g.leftFraction,g.rightFraction,ProjectCalibration.identity)
                ?.takeIf{it.confidence!=ConfidenceTier.RED && it.diameterCm.isFinite() && it.diameterCm>0}?.diameterCm?.toDouble()
            else null
        }
        require(next(root)==station){"Station already saved or out of sequence"}
        val parent=File(root,id.toString())
        check(parent.isDirectory || parent.mkdirs()){"Cannot create station directory"}
        check(parent.usableSpace>=RawCaptureStore.MIN_FREE_BYTES){"Insufficient storage"}
        val measurementID=UUID.randomUUID().toString()
        val temp=File(root.parentFile,".dbh-staging-$measurementID")
        check(temp.mkdir()){"Cannot stage station"}
        try{
            val depth=RawCaptureEvidenceIO.writeFrame(recorded,"shutter",temp)
            val image=requireNotNull(RawCaptureEvidenceIO.attachImage(photo.metadata,photo.data,null,"shutter",temp))
            val meta=buildJsonObject{
                put("schema","dbh_distance_station_v1");put("platform","android");put("session_id",id.toString())
                put("recorded_at",java.time.Instant.now().toString())
                put("measurement_id",measurementID);put("tree_id",treeID);put("reference_dbh_cm",JsonPrimitive(referenceCM))
                put("dtape_dbh_cm_at_start",JsonPrimitive(tapeCM));put("caliper_dbh_cm_at_start",JsonPrimitive(caliperCM))
                put("clinometer_height_m_at_start",JsonPrimitive(clinometerHeightM));put("laser_height_m_at_start",JsonPrimitive(laserHeightM))
                put("target_distance_m",station);put("sensor_center_distance_m",JsonPrimitive(centreDistance(frame,w,h)))
                put("tape_mark_inches",tapeInches(station));put("tape_mark_m",tapeInches(station)*0.0254)
                put("auto_dbh_cm",JsonPrimitive(cm));put("viewport_size",JsonArray(listOf(JsonPrimitive(w),JsonPrimitive(h))))
                put("screen_bracket",guide?.let{JsonArray(listOf(JsonPrimitive(it.leftFraction),JsonPrimitive(it.rightFraction)))}?:JsonNull)
                put("screen_mask",observation?.mask?.let{m->buildJsonObject{put("width",m.width);put("height",m.height)
                    put("runs",JsonArray(m.runs.map{r->JsonArray(listOf(r.row,r.start,r.end).map{JsonPrimitive(it)})}))}}?:JsonNull)
                put("model","yolo26_alignment.onnx");put("inference_ran",inferenceRan);put("calibration","identity")
                put("depth_source","arcore_raw_depth")
                put("auto_status",when{cm!=null->"measured";!inferenceRan->"inference_unavailable";guide==null->"no_centered_bracket";else->"depth_not_qualified"})
                put("image",RawCaptureEvidence.imageJson(image));put("frame",RawCaptureEvidence.frameJson(depth))
            }
            RawCaptureEvidenceIO.write(meta.toString().toByteArray(Charsets.UTF_8),"station.json",temp)
            val dest=File(parent,"${station}m")
            DistanceStationIntegrity.problem(temp,id.toString(),station,treeID)?.let{error("Could not verify $it. Retry this station.")}
            synchronized(commitLock){
                var backup:File?=null
                if(dest.exists()){
                    check(DistanceStationIntegrity.problem(dest,id.toString(),station,treeID)!=null){"Station already saved"}
                    val recovery=File(root.parentFile,"dbh-distance-recovery/$id")
                    check(recovery.isDirectory || recovery.mkdirs()){"Cannot preserve incomplete station"}
                    val old=File(recovery,"${station}m-$measurementID")
                    check(dest.renameTo(old)){"Cannot preserve incomplete station"};backup=old
                }
                if(!temp.renameTo(dest)){backup?.renameTo(dest);error("Cannot commit station")}
            }
            return cm
        } finally { if(temp.exists())temp.deleteRecursively() }
    }
}
