package com.hcjeong.forestix.sensors

import org.junit.Assert.*
import org.junit.Test
import java.nio.file.Files
import kotlinx.serialization.json.*

class RawInertialRecordingTest {
    private fun buffer(max:Int=40000,duration:Double=120.0,available:Boolean=true)=RawIMUBuffer(max,duration).also{b->
        b.arm(listOf("accelerometer","gyroscope").map{RawIMUStream(it,"synthetic",listOf("x","y","z"),listOf("1","1","1"),available,.01)})}
    private fun append(b:RawIMUBuffer,t:Long,stream:String="accelerometer") {
        b.append(RawIMUSample(stream,t.toString(),t.toString(),listOf(1.0,2.0,3.0)),t/1e9)
    }
    private fun begin(b:RawIMUBuffer){b.begin("synthetic-tree",10.0,RawIMUEvent("anchor","10000000000","10000000000"))}
    private fun complete(b:RawIMUBuffer){append(b,10_010_000_000);append(b,10_020_000_000,"gyroscope")
        b.mark(RawIMUEvent("base","11000000000"));b.mark(RawIMUEvent("top","12000000000"))}
    @Test fun preRollAndIdentityStayCorrect(){val b=buffer();append(b,1_000_000_000);append(b,8_000_000_000);append(b,9_000_000_000);begin(b);complete(b)
        val r=b.finish()!!;assertEquals(4,r.samples.size);assertEquals("8000000000",r.samples.first().timestamp)
        assertEquals("synthetic-tree",r.measurementId);assertEquals("captured",r.status)}
    @Test fun nativeNanosecondTimestampIsNotRoundedThroughDouble(){val b=buffer();begin(b)
        val stamp=10_000_000_001L;append(b,stamp);val j=b.finish()!!.json()
        assertEquals(stamp.toString(),j["samples"]!!.jsonArray.first().jsonObject["timestamp"]!!.jsonPrimitive.content)}
    @Test fun inFlightPreRollCallbackDoesNotCapMeasurement(){val b=buffer();begin(b);append(b,9_999_000_000);complete(b)
        val r=b.finish()!!;assertFalse(r.capped);assertEquals(3,r.samples.size);assertEquals("captured",r.status)}
    @Test fun pauseAndResumeArePartialAndDoNotAddBackgroundSamples(){val b=buffer();begin(b);complete(b)
        b.pause("12000000000","background");append(b,13_000_000_000);b.resume("14000000000");append(b,14_000_000_000)
        val r=b.finish()!!;assertEquals(3,r.samples.size);assertEquals(1,r.interruptions);assertEquals("partial",r.status)
        assertEquals(listOf("anchor","base","top","pause","resume"),r.events.map{it.event})}
    @Test fun timeAndCountCapsAreExplicit(){for(b in listOf(buffer(max=2),buffer(duration=.015))){begin(b);append(b,10_010_000_000);append(b,10_020_000_000);append(b,10_030_000_000)
        val r=b.finish()!!;assertTrue(r.capped);assertTrue(r.samples.size<=2);assertEquals("partial",r.status)}}
    @Test fun unavailableSensorsNeverBecomeZeros(){val b=buffer(available=false);begin(b);append(b,10_010_000_000)
        val r=b.finish()!!;assertEquals("unavailable",r.status);assertTrue(r.samples.isEmpty())}
    @Test fun invalidSamplesAreDroppedExplicitly(){val b=buffer();begin(b)
        b.append(RawIMUSample("accelerometer","10000000000","10000000000",listOf(Double.NaN,0.0,0.0)),10.0)
        b.append(RawIMUSample("accelerometer","10000000000","10000000000",listOf(0.0)),10.0)
        val r=b.finish()!!;assertEquals(2,r.droppedSamples);assertTrue(r.samples.isEmpty());r.json().toString()}
    @Test fun finishIsOneShotAndSnapshotIsImmutable(){val b=buffer();begin(b);complete(b);val r=b.finish()!!
        append(b,13_000_000_000);b.resume("13000000000");assertNull(b.finish());assertTrue(b.needsFreshArm());assertEquals(2,r.samples.size)}
    @Test fun cadenceAndDiscontinuitiesAreMeasured(){val b=buffer();begin(b)
        listOf(10_010_000_000,10_020_000_000,10_020_000_000,10_520_000_000).forEach{append(b,it)}
        val s=b.finish()!!.json()["streamStatistics"]!!.jsonObject["accelerometer"]!!.jsonObject
        assertEquals(4,s["count"]!!.jsonPrimitive.int);assertEquals(1,s["nonIncreasingTimestamps"]!!.jsonPrimitive.int)
        assertEquals(.5,s["maximumGapSeconds"]!!.jsonPrimitive.double,1e-9)}
    @Test fun fileChecksumAndIdentityAreVerified(){val dir=Files.createTempDirectory("forestix-imu-synthetic-").toFile()
        try{val b=buffer();begin(b);complete(b);val r=b.finish()!!
            assertThrows(IllegalArgumentException::class.java){r.write("other-tree",dir)}
            val a=r.write("synthetic-tree",dir);val f=RawCaptureEvidence.proof(a["file"]!!.jsonObject)
            val stored=Json.parseToJsonElement(f.read(dir).toString(Charsets.UTF_8)).jsonObject
            assertEquals("synthetic-tree",stored["measurementId"]!!.jsonPrimitive.content)
            f.verifyContents(dir)
            assertThrows(IllegalArgumentException::class.java){r.write("synthetic-tree",dir)}
            assertEquals(listOf("imu.json"),dir.list()!!.toList())
            val damaged=f.read(dir).also { it[it.lastIndex]=0 }
            java.io.File(dir,"imu.json").writeBytes(damaged)
            assertThrows(IllegalArgumentException::class.java){f.read(dir)}
            assertThrows(IllegalArgumentException::class.java){f.verifyContents(dir)}
        }finally{dir.deleteRecursively()}}

    @Test fun streamedBytesMatchLegacyJsonIncludingUnicodeAndInterleavedCadence(){
        val b=buffer();begin(b);complete(b)
        append(b,10_010_000_000);append(b,10_120_000_003,"gyroscope");append(b,10_113_000_002)
        b.mark(RawIMUEvent("note","12000000000",note="바람 \"gust\"\n"))
        b.observe(RawHeightObservation("10000000001","10010000000",List(16){1.25},null,"TRACKING",null,"nominal",null,null,null))
        val first=b.finish()!!
        val expected=buildJsonObject {
            put("schema",1);put("measurementId",first.measurementId);put("platform","android");put("status",first.status)
            put("sensorTimeUnit","nanoseconds");put("hostTimeUnit","nanoseconds")
            put("sensorClock","SensorEvent.timestamp: BOOTTIME, same clock as elapsedRealtimeNanos")
            put("hostClock","SystemClock.elapsedRealtimeNanos: BOOTTIME")
            put("arTimeUnit","nanoseconds (ARCore Frame.timestamp); preserve native clock, do not assume same epoch as BOOTTIME")
            put("axes","device-fixed: x right, y top, z out of screen; independent of display rotation")
            put("includesCameraInInertialSamples",false);put("maximumDurationSeconds",first.maximumDurationSeconds)
            put("streams",JsonArray(first.streams.map{it.json()}));put("samples",JsonArray(first.samples.map{it.json()}))
            put("events",JsonArray(first.events.map{it.json()}));put("observations",JsonArray(first.observations.map{it.json()}))
            put("droppedSamples",first.droppedSamples);put("capped",first.capped);put("interruptions",first.interruptions)
            put("streamStatistics",buildJsonObject { first.streams.forEach { spec ->
                val rows=first.samples.filter{it.stream==spec.name}
                val delta=rows.zipWithNext{a,b->(b.timestamp.toLong()-a.timestamp.toLong())/1e9}
                val positive=delta.filter{it>0}
                put(spec.name,buildJsonObject {
                    put("count",rows.size);rows.firstOrNull()?.let{put("firstTimestamp",it.timestamp)}
                    rows.lastOrNull()?.let{put("lastTimestamp",it.timestamp)}
                    if(positive.isNotEmpty()){put("meanIntervalSeconds",positive.average());put("maximumGapSeconds",positive.max())}
                    put("nonIncreasingTimestamps",delta.count{it<=0})
                })
            } })
        }.toString().toByteArray(Charsets.UTF_8)
        val dir=Files.createTempDirectory("forestix-imu-byte-compat-").toFile()
        try {
            val proof=RawCaptureEvidence.proof(first.write(first.measurementId,dir)["file"]!!.jsonObject)
            assertArrayEquals(expected,proof.read(dir))
        } finally { dir.deleteRecursively() }
    }

    @Test fun maximumLengthStreamWritesValidProofWithoutDroppingSensorRows(){
        val b=buffer();begin(b)
        repeat(40_000){i -> append(b,10_000_000_001L+i*1_000_000L,if(i%2==0)"accelerometer" else "gyroscope")}
        b.mark(RawIMUEvent("base","34000000000"));b.mark(RawIMUEvent("top","50000000000"))
        val recording=b.finish()!!
        val dir=Files.createTempDirectory("forestix-imu-long-synthetic-").toFile()
        try {
            val result=recording.write(recording.measurementId,dir)
            assertEquals(40_000,result["sampleCount"]!!.jsonPrimitive.int)
            assertEquals("captured",result["status"]!!.jsonPrimitive.content)
            val proof=RawCaptureEvidence.proof(result["file"]!!.jsonObject)
            assertTrue(proof.bytes>3_000_000)
            proof.verifyContents(dir)
            var rows=0
            java.io.File(dir,"imu.json").inputStream().buffered().use { input ->
                val marker="\"received\":\"".toByteArray()
                var offset=0
                while(true){
                    val byte=input.read()
                    if(byte<0)break
                    offset=when {
                        byte==marker[offset].toInt() -> offset+1
                        byte==marker[0].toInt() -> 1
                        else -> 0
                    }
                    if(offset==marker.size){rows++;offset=0}
                }
            }
            assertEquals(40_000,rows)
        } finally { dir.deleteRecursively() }
    }
    @Test fun concurrentSensorsCannotOverflowBuffer(){val b=buffer(max=500);begin(b)
        val workers=(0..3).map{Thread{repeat(1000){append(b,10_010_000_000)}}.also{it.start()}}
        workers.forEach{it.join()};val r=b.finish()!!;assertEquals(500,r.samples.size);assertTrue(r.capped)}
    @Test fun observationKeepsBothTransformsAndTrackingThermalClocks(){val b=buffer();begin(b);complete(b)
        val camera=List(16){1.25};val anchor=List(16){2.5}
        b.observe(RawHeightObservation("10000000001","10010000000",camera,anchor,"PAUSED","EXCESSIVE_MOTION","PowerManager:3",
            "10000000001","10005000000",1.0/60,"10009999999","PAUSED"))
        val r=b.finish()!!;assertEquals(camera,r.observations.single().cameraPose);assertEquals(anchor,r.observations.single().anchorPose)
        val j=r.json()["observations"]!!.jsonArray.single().jsonObject
        assertEquals("10000000001",j["arTimestamp"]!!.jsonPrimitive.content)
        assertEquals("EXCESSIVE_MOTION",j["trackingReason"]!!.jsonPrimitive.content);assertEquals("PowerManager:3",j["thermalState"]!!.jsonPrimitive.content)}
    @Test fun observationLimitIsBoundedAndExplicit(){val b=buffer();begin(b)
        val missing=RawHeightObservation(null,"11000000000",null,null,"frame_delivery_stale",null,"unknown",null,null,null)
        repeat(800){b.observe(missing)};val r=b.finish()!!;assertEquals(700,r.observations.size);assertTrue(r.capped)
        assertEquals("partial",r.status);assertNull(r.observations.first().cameraPose)}
    @Test fun eventOverflowIsNotReportedComplete(){val b=buffer();begin(b);complete(b)
        repeat(200){b.mark(RawIMUEvent("sensor_accuracy","11000000000"))}
        val r=b.finish()!!;assertEquals(128,r.events.size);assertTrue(r.capped);assertEquals("partial",r.status)}
}
