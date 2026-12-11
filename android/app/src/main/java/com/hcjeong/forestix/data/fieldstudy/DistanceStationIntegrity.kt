package com.hcjeong.forestix.data.fieldstudy

import kotlinx.serialization.json.*
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption
import java.security.MessageDigest
import java.util.UUID

/** Empty/low-confidence pixels and null DBH are observations, not file errors. */
object DistanceStationIntegrity {
    const val DIRECTORY="dbh-distance-validation"
    private fun hash(f:File):String {
        val md=MessageDigest.getInstance("SHA-256")
        f.inputStream().use { stream ->
            val buf=ByteArray(64*1024)
            while(true){val n=stream.read(buf);if(n<0)break;md.update(buf,0,n)}
        }
        return hex(md.digest())
    }
    private fun hex(bytes:ByteArray)=bytes.joinToString(""){"%02x".format(it.toInt() and 255)}
    fun problem(dir:File,session:String,station:Int,tree:String?=null,exported:((String)->FieldExportFileProof?)?=null):String? {
        var checking="station.json"
        try {
            require(Files.isDirectory(dir.toPath(),LinkOption.NOFOLLOW_LINKS))
            val mf=File(dir,checking)
            require(Files.isRegularFile(mf.toPath(),LinkOption.NOFOLLOW_LINKS) && mf.length() in 1..16L*1024*1024)
            val data=mf.readBytes()
            if(exported!=null)require(exported(checking)?.sha256==hex(MessageDigest.getInstance("SHA-256").digest(data)))
            val m=Json.parseToJsonElement(data.decodeToString()).jsonObject
            fun JsonObject.str(key:String)=getValue(key).jsonPrimitive.content
            require(m.str("schema")=="dbh_distance_station_v1" && m.str("platform")=="android" &&
                UUID.fromString(session).toString()==session && m.str("session_id")==session &&
                UUID.fromString(m.str("measurement_id")).toString()==m.str("measurement_id") &&
                m.str("tree_id").isNotEmpty() && (tree==null || m.str("tree_id")==tree) &&
                m.getValue("target_distance_m").jsonPrimitive.int==station)
            val im=m.getValue("image").jsonObject;val fr=m.getValue("frame").jsonObject
            require(im.str("source_frame_id").isNotEmpty() && im.str("source_frame_id")==fr.str("source_frame_id"))
            fun pixels(o:JsonObject):Long {
                val w=o.getValue("width").jsonPrimitive.int;val h=o.getValue("height").jsonPrimitive.int
                require(w in 1..4096 && h in 1..4096);return w.toLong()*h
            }
            fun check(parent:JsonObject,key:String,name:String,size:Long?=null){
                checking=name
                val p=parent.getValue(key).jsonObject;val bytes=p.getValue("bytes").jsonPrimitive.long
                require(p.str("file")==name && bytes in 1..32L*1024*1024 && (size==null || size==bytes))
                if(exported!=null){
                    val proof=requireNotNull(exported(name));require(proof.bytes==bytes && proof.sha256==p.str("sha256"))
                }else{
                    val f=File(dir,name)
                    require(Files.isRegularFile(f.toPath(),LinkOption.NOFOLLOW_LINKS) && f.length()==bytes && hash(f)==p.str("sha256"))
                }
            }
            val n=pixels(fr)
            check(im,"file","image_shutter.jpg");check(fr,"depth","input_shutter.f32",n*4);check(fr,"confidence","input_shutter.conf",n)
            checking="station.json"
            val aux=fr.getValue("auxiliary_raw_depth").jsonObject;val rn=pixels(aux)
            check(aux,"depth","aux_raw_shutter.u16",rn*2);check(aux,"confidence","aux_raw_shutter.conf.u8",rn)
            return null
        }catch(_:Exception){return checking}
    }
    fun audit(root:File,inventory:Map<String,FieldExportFileProof>):List<FieldExportIssue> = buildList {
        if(!root.exists())return@buildList
        for(dir in checkNotNull(root.listFiles())){
            // The log/CSV index validates this file separately. It is not a
            // distance session, and the hidden sessions still retain evidence.
            if (dir.name == DistanceValidationLog.DELETED_INDEX) continue
            val session=dir.name;val prefix="application/$DIRECTORY/$session/"
            if(runCatching{UUID.fromString(session).toString()}.getOrNull()!=session || !dir.isDirectory){
                add(FieldExportIssue("invalid_distance_session",prefix));continue
            }
            val names=checkNotNull(dir.list()).toSet()
            val last=if("height.json" in names)5 else (1..5).lastOrNull{"${it}m" in names}?:0
            for(n in 1..last){
                val part="${n}m/"
                val bad=problem(File(dir,part),session,n,exported={inventory[prefix+part+it]})
                if(bad!=null)add(FieldExportIssue("incomplete_distance_station",prefix+part+bad))
            }
        }
    }
}
