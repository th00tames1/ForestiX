package com.hcjeong.forestix.sensors

import java.io.File
import java.io.FileOutputStream
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.DigestOutputStream
import java.security.MessageDigest
import java.util.Collections
import kotlinx.serialization.json.*

data class RawIMUStream(val name:String,val source:String,val columns:List<String>,val units:List<String>,
    val available:Boolean,val requestedIntervalSeconds:Double,val referenceFrame:String?=null) {
    fun json()=buildJsonObject {
        put("name",name);put("source",source);put("columns",JsonArray(columns.map(::JsonPrimitive)))
        put("units",JsonArray(units.map(::JsonPrimitive)));put("available",available)
        put("requestedIntervalSeconds",requestedIntervalSeconds);referenceFrame?.let{put("referenceFrame",it)}
    }
}
data class RawIMUSample(val stream:String,val timestamp:String,val received:String,val values:List<Double>) {
    fun json()=buildJsonObject { put("stream",stream);put("timestamp",timestamp);put("received",received)
        put("values",JsonArray(values.map(::JsonPrimitive))) }
}
data class RawIMUEvent(val event:String,val hostTimestamp:String,val arTimestamp:String?=null,
    val cameraPose:List<Double>?=null,val note:String?=null) {
    fun json()=buildJsonObject { put("event",event);put("hostTimestamp",hostTimestamp)
        arTimestamp?.let{put("arTimestamp",it)};cameraPose?.let{put("cameraPose",JsonArray(it.map(::JsonPrimitive)))}
        note?.let{put("note",it)} }
}
data class RawHeightObservation(val arTimestamp:String?,val observedHostTimestamp:String,
    val cameraPose:List<Double>?,val anchorPose:List<Double>?,val trackingState:String,val trackingReason:String?,
    val thermalState:String,val deliveredArTimestamp:String?,val deliveryHostTimestamp:String?,
    val nativeFrameIntervalSeconds:Double?,val monotonicHostTimestamp:String?=null,val anchorTrackingState:String?=null) {
    fun json()=buildJsonObject {
        arTimestamp?.let{put("arTimestamp",it)};put("observedHostTimestamp",observedHostTimestamp)
        put("poseConvention","column-major 4x4 camera/anchor to AR world, metres; y up; camera looks along -z")
        cameraPose?.let{put("cameraPose",JsonArray(it.map(::JsonPrimitive)))}
        anchorPose?.let{put("anchorPose",JsonArray(it.map(::JsonPrimitive)))}
        put("trackingState",trackingState);trackingReason?.let{put("trackingReason",it)};put("thermalState",thermalState)
        deliveredArTimestamp?.let{put("deliveredArTimestamp",it)};deliveryHostTimestamp?.let{put("deliveryHostTimestamp",it)}
        nativeFrameIntervalSeconds?.let{put("nativeFrameIntervalSeconds",it)}
        monotonicHostTimestamp?.let{put("monotonicHostTimestamp",it)};anchorTrackingState?.let{put("anchorTrackingState",it)}
    }
}
data class RawInertialRecording(val measurementId:String,val streams:List<RawIMUStream>,val samples:List<RawIMUSample>,
    val events:List<RawIMUEvent>,val observations:List<RawHeightObservation>,val droppedSamples:Int,val capped:Boolean,
    val interruptions:Int,val maximumDurationSeconds:Double) {
    val status:String get() {
        val required=listOf("accelerometer","gyroscope")
        if(!required.all{n->streams.any{it.name==n&&it.available}})return "unavailable"
        return if(capped||droppedSamples>0||interruptions>0||!listOf("anchor","base","top").all{n->events.any{it.event==n}}||
            !required.all{n->samples.any{it.stream==n}}||events.any{it.event=="sensor_error"}) "partial" else "captured"
    }
    private fun header(recordedStatus:String)=buildJsonObject {
        put("schema",1);put("measurementId",measurementId);put("platform","android");put("status",recordedStatus)
        put("sensorTimeUnit","nanoseconds");put("hostTimeUnit","nanoseconds")
        put("sensorClock","SensorEvent.timestamp: BOOTTIME, same clock as elapsedRealtimeNanos")
        put("hostClock","SystemClock.elapsedRealtimeNanos: BOOTTIME")
        put("arTimeUnit","nanoseconds (ARCore Frame.timestamp); preserve native clock, do not assume same epoch as BOOTTIME")
        put("axes","device-fixed: x right, y top, z out of screen; independent of display rotation")
        put("includesCameraInInertialSamples",false);put("maximumDurationSeconds",maximumDurationSeconds)
    }

    private class Cadence {
        private var first:String?=null
        private var last:String?=null
        private var lastNanos=0L
        private var count=0
        private var nonIncreasing=0
        private var positiveCount=0
        private var positiveSum=0.0
        private var largestGap=0.0

        fun add(timestamp:String) {
            if(first==null) first=timestamp
            val nanos=timestamp.toLong()
            if(count>0) {
                val elapsed=(nanos-lastNanos)/1e9
                if(elapsed>0) {
                    positiveCount++
                    positiveSum+=elapsed
                    largestGap=maxOf(largestGap,elapsed)
                } else nonIncreasing++
            }
            lastNanos=nanos
            last=timestamp
            count++
        }

        fun json()=buildJsonObject {
            put("count",count)
            first?.let { put("firstTimestamp",it) }
            last?.let { put("lastTimestamp",it) }
            if(positiveCount>0) {
                put("meanIntervalSeconds",positiveSum/positiveCount)
                put("maximumGapSeconds",largestGap)
            }
            put("nonIncreasingTimestamps",nonIncreasing)
        }
    }

    private fun writeJson(out:Appendable,recordedStatus:String) {
        fun writeField(name:String,value:JsonElement) {
            out.append(JsonPrimitive(name).toString()).append(':').append(value.toString())
        }
        fun <T> writeArray(name:String,values:List<T>,row:(T)->JsonObject) {
            out.append(',').append(JsonPrimitive(name).toString()).append(":[")
            values.forEachIndexed { index,value ->
                if(index>0) out.append(',')
                out.append(row(value).toString())
            }
            out.append(']')
        }
        out.append('{')
        header(recordedStatus).entries.forEachIndexed { index,(name,value) ->
            if(index>0) out.append(',')
            writeField(name,value)
        }
        val cadence=streams.associate { it.name to Cadence() }
        writeArray("streams",streams,RawIMUStream::json)
        writeArray("samples",samples) { sample ->
            cadence[sample.stream]?.add(sample.timestamp)
            sample.json()
        }
        writeArray("events",events,RawIMUEvent::json)
        writeArray("observations",observations,RawHeightObservation::json)
        footer(cadence).forEach { (name,value) -> out.append(',');writeField(name,value) }
        out.append('}')
    }

    private fun footer(cadence:Map<String,Cadence>)=buildJsonObject {
        put("droppedSamples",droppedSamples);put("capped",capped);put("interruptions",interruptions)
        put("streamStatistics",buildJsonObject { cadence.forEach { (name,cadence) -> put(name,cadence.json()) } })
    }

    // Small in-memory view for tests. Field capture always calls write().
    internal fun json()=Json.parseToJsonElement(buildString { writeJson(this,status) }).jsonObject

    fun write(id:String,directory:File):JsonObject {
        require(id==measurementId){"IMU measurement identity mismatch"}
        val destination=File(directory,"imu.json")
        require(!destination.exists()){"IMU sidecar already exists"}
        val recordedStatus=status
        val temporary=File.createTempFile("imu_",".pending",directory)
        val digest=MessageDigest.getInstance("SHA-256")
        FileOutputStream(temporary).use { file ->
            DigestOutputStream(file,digest).bufferedWriter(Charsets.UTF_8).use { json ->
                writeJson(json,recordedStatus)
                json.flush()
                file.fd.sync()
            }
        }
        val bytes=temporary.length()
        require(bytes in 1L..32L*1024*1024){"Invalid IMU evidence length"}
        // Verify the temporary file before publishing it under the final name.
        val pending=RawCapturedFile(temporary.name,bytes.toInt(),RawCaptureEvidenceIO.hexDigest(digest.digest()))
        pending.verifyContents(directory)
        val f=pending.copy(file=destination.name)
        val checkedDestination=f.checkedFile(directory)
        try { Files.move(temporary.toPath(),checkedDestination.toPath(),StandardCopyOption.ATOMIC_MOVE) }
        catch (_:AtomicMoveNotSupportedException) { Files.move(temporary.toPath(),checkedDestination.toPath()) }
        return buildJsonObject { put("file",buildJsonObject { put("file",f.file);put("bytes",f.bytes);put("sha256",f.sha256) })
            put("status",recordedStatus);put("sampleCount",samples.size);put("observationCount",observations.size) }
    }
}
/** Thread-safe bounded evidence; never enters the measurement algorithm. */
class RawIMUBuffer(private val maximumSamples:Int=40_000,private val maximumDuration:Double=120.0) {
    private var streams=emptyList<RawIMUStream>()
    private var samples=ArrayList<RawIMUSample>();private var hostTimes=ArrayList<Double>()
    private var events=ArrayList<RawIMUEvent>();private var observations=ArrayList<RawHeightObservation>()
    private var id:String?=null;private var start:Double?=null;private var active=false;private var finished=false
    private var capped=false;private var dropped=0;private var interruptions=0
    @Synchronized fun needsFreshArm()=streams.isEmpty()||finished
    @Synchronized fun arm(specs:List<RawIMUStream>) {
        streams=specs.toList();samples.clear();hostTimes.clear();events.clear();observations.clear()
        id=null;start=null;active=true;finished=false;capped=false;dropped=0;interruptions=0
    }
    @Synchronized fun resume(host:String){if(!finished&&!capped){if(!active&&id!=null)mark(RawIMUEvent("resume",host));active=true}}
    @Synchronized fun pause(host:String,reason:String){if(active&&!finished&&id!=null){interruptions++;mark(RawIMUEvent("pause",host,note=reason))};active=false}
    @Synchronized fun begin(id:String,hostSeconds:Double,event:RawIMUEvent) {
        val kept=samples.indices.filter{hostTimes[it]>=hostSeconds-2}
        samples=ArrayList(kept.map{samples[it]});hostTimes=ArrayList(kept.map{hostTimes[it]})
        this.id=id;start=hostSeconds;events.clear();events.add(event);observations.clear();finished=false;capped=false;dropped=0;interruptions=0
    }
    @Synchronized fun mark(event:RawIMUEvent){
        if(id==null||finished)return
        if(events.size<128)events.add(event)else capped=true
    }
    @Synchronized fun observe(observation:RawHeightObservation){
        if(id==null||!active||finished||capped)return
        if(observations.size>=700){capped=true;dropped++;return};observations.add(observation)
    }
    @Synchronized fun append(sample:RawIMUSample,hostSeconds:Double):Boolean {
        if(!active||finished||capped)return false
        val spec=streams.firstOrNull{it.name==sample.stream}
        if(spec==null||!spec.available||spec.columns.size!=sample.values.size||!sample.values.all{it.isFinite()}||
            sample.timestamp.toLongOrNull()==null||sample.received.toLongOrNull()==null||!hostSeconds.isFinite()){dropped++;return true}
        val begin=start
        if(begin!=null){
            if(hostSeconds<begin-2){dropped++;return true}
            if(samples.size>=maximumSamples||hostSeconds-begin>maximumDuration){capped=true;dropped++;active=false;return false}}
        else if(samples.size>=2000){samples.subList(0,1000).clear();hostTimes.subList(0,1000).clear()}
        samples.add(sample);hostTimes.add(hostSeconds);return true
    }
    @Synchronized fun finish():RawInertialRecording? {
        val id=id?:return null;if(finished)return null;finished=true;active=false
        // Transfer the finished buffers instead of copying potentially tens of
        // thousands of references. Re-arming writes only to the new buffers.
        val recording=RawInertialRecording(id,streams,Collections.unmodifiableList(samples),
            Collections.unmodifiableList(events),Collections.unmodifiableList(observations),dropped,capped,interruptions,maximumDuration)
        samples=ArrayList();hostTimes=ArrayList();events=ArrayList();observations=ArrayList()
        return recording
    }
}
