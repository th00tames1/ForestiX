package com.hcjeong.forestix.data.fieldstudy

import com.hcjeong.forestix.common.Units
import com.hcjeong.forestix.data.FieldLogDeleteConflict
import kotlinx.serialization.json.*
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption.NOFOLLOW_LINKS
import java.nio.file.StandardCopyOption.*
import java.util.UUID

/** Session-scoped references and five metadata rows. Do not load camera payloads on log entry. */
object DistanceValidationLog {
    internal const val DELETED_INDEX = "field-log-tombstones.json"
    data class Station(val id:String,val date:String,val status:String,val cm:Double?,val range:Double?)
    data class Tree(val id:String,val treeID:String,val stations:Map<Int,Station>,val tape:Double?,val caliper:Double?,
        val legacy:Double?,val height:Double?,val issue:String?,val revision:String?,
        val clinometerHeightM:Double?,val laserHeightM:Double?){
        val date get()=stations.values.minOfOrNull{it.date}.orEmpty()
    }
    fun parse(text:String):Double? = parsePositive(text,"Enter a positive diameter in cm or leave it blank.")
    fun parseHeight(text:String,inFeet:Boolean):Double? =
        parsePositive(text,"Enter a positive height in ${if(inFeet) "ft" else "m"} or leave it blank.")
            ?.let{if(inFeet)Units.feetToMeters(it) else it}
    fun heightInput(meters:Double?,inFeet:Boolean):String =
        meters?.let{if(inFeet)Units.metersToFeet(it) else it}?.toString().orEmpty()
    private fun parsePositive(text:String,error:String):Double? {
        if(text.isBlank())return null
        val n=text.trim().replace(',','.').toDoubleOrNull()
        require(n!=null && n.isFinite() && n>0){error}
        return n
    }
    private fun read(f:File):JsonObject {
        require(Files.isRegularFile(f.toPath(),NOFOLLOW_LINKS) && f.length()<=16L*1024*1024)
        return Json.parseToJsonElement(f.readText()).jsonObject
    }
    private fun JsonObject.s(k:String)=getValue(k).jsonPrimitive.content
    private fun JsonObject.n(k:String)=get(k)?.takeUnless{it==JsonNull}?.jsonPrimitive?.double?.also{require(it.isFinite())}
    private fun tree(dir:File):Tree?{
        val id=dir.name
        if(!Files.isDirectory(dir.toPath(),NOFOLLOW_LINKS)||runCatching{UUID.fromString(id).toString()}.getOrNull()!=id)return null
        var name:String?=null;var issue:String?=null
        var tape:Double?=null;var caliper:Double?=null;var legacy:Double?=null;var height:Double?=null;var revision:String?=null
        var clinometer:Double?=null;var laser:Double?=null
        val rows=mutableMapOf<Int,Station>()
        for(n in 1..5){
            val sub=File(dir,"${n}m");if(!sub.exists())continue
            try{
                val m=read(File(sub,"station.json"));val t=m.s("tree_id")
                require(m.s("session_id")==id && m.getValue("target_distance_m").jsonPrimitive.int==n && t.isNotBlank() && (name==null||name==t))
                val row=Station(UUID.fromString(m.s("measurement_id")).toString(),m.s("recorded_at"),m.s("auto_status"),m.n("auto_dbh_cm"),m.n("sensor_center_distance_m"))
                if(name==null){
                    clinometer=m.n("clinometer_height_m_at_start");laser=m.n("laser_height_m_at_start")
                    tape=m.n("dtape_dbh_cm_at_start");caliper=m.n("caliper_dbh_cm_at_start");legacy=m.n("reference_dbh_cm");name=t
                }
                rows[n]=row
            }catch(_:Exception){issue="Unreadable station metadata."}
        }
        if(name==null && issue==null)return null
        val ref=File(dir,"references.json")
        if(ref.exists())try{
            val e=read(ref);require(e.s("tree_id")==name && e.s("session_id")==id)
            revision=UUID.fromString(e.s("revision")).toString()
            tape=e.n("dtape_dbh_cm");caliper=e.n("caliper_dbh_cm");require(listOfNotNull(tape,caliper).all{it>0})
            // Older edits only override diameters; a new blank height explicitly clears it.
            if(e["height_references_saved"]?.jsonPrimitive?.booleanOrNull==true){
                clinometer=e.n("clinometer_height_m");laser=e.n("laser_height_m")
                require(listOfNotNull(clinometer,laser).all{it>0})
            }
        }catch(_:Exception){tape=null;caliper=null;clinometer=null;laser=null;issue="Unreadable reference metadata."}
        val h=File(dir,"height.json")
        if(h.exists())try{
            val e=read(h);require(e.s("tree_id")==name && e.s("session_id")==id);height=requireNotNull(e.n("height_m"))
        }catch(_:Exception){issue="Unreadable height metadata."}
        return Tree(id,name?:id,rows,tape,caliper,legacy,height,issue,revision,clinometer,laser)
    }
    private fun deletedSessionIds(root: File): Set<String> {
        val file = File(root, DELETED_INDEX)
        if (Files.notExists(file.toPath(), NOFOLLOW_LINKS)) return emptySet()
        val index = read(file)
        require(index.s("schema") == "dbh_distance_field_log_tombstones_v1")
        val ids = index.getValue("session_ids").jsonArray.map {
            it.jsonPrimitive.content.also { id -> require(UUID.fromString(id).toString() == id) }
        }
        require(ids.distinct().size == ids.size)
        return ids.toSet()
    }

    @Synchronized fun list(root:File):List<Tree> {
        if (!root.exists()) return emptyList()
        val deleted = deletedSessionIds(root)
        return checkNotNull(root.listFiles()).filterNot { it.name in deleted }.mapNotNull(::tree)
            .sortedWith(compareByDescending<Tree>{it.date}.thenByDescending{it.id})
    }

    /** Atomically hide exactly the selected validation runs from the log/CSV.
     * Leave every station, raw capture, reference and height file in place. */
    @Synchronized fun deleteFromLog(expected: List<Tree>, root: File) {
        val deleted = deletedSessionIds(root)
        val ids = expected.map { it.id }
        if (ids.isEmpty() || ids.distinct().size != ids.size || expected.any {
                runCatching { UUID.fromString(it.id).toString() }.getOrNull() != it.id ||
                    it.id in deleted || tree(File(root, it.id)) != it
            }) throw FieldLogDeleteConflict()
        val index = buildJsonObject {
            put("schema", "dbh_distance_field_log_tombstones_v1")
            put("session_ids", JsonArray((deleted + ids).sorted().map(::JsonPrimitive)))
        }
        val tmp = File.createTempFile(".dbh-distance-log-", ".tmp", root.parentFile)
        try {
            tmp.outputStream().use { it.write(index.toString().toByteArray(Charsets.UTF_8)); it.fd.sync() }
            Files.move(tmp.toPath(), File(root, DELETED_INDEX).toPath(), ATOMIC_MOVE, REPLACE_EXISTING)
        } finally { tmp.delete() }
    }
    @Synchronized fun update(snapshot:Tree,tape:String,caliper:String,root:File,
        clinometer:String?=null,laser:String?=null,heightInFeet:Boolean=false){
        val a=parse(tape);val b=parse(caliper);require(UUID.fromString(snapshot.id).toString()==snapshot.id)
        val dir=File(root,snapshot.id);val now=tree(dir)
        check(now!=null && now.treeID==snapshot.treeID && now.issue==null && now.revision==snapshot.revision &&
            snapshot.id !in deletedSessionIds(root)){"Record changed or unreadable. Reopen it before editing."}
        val clinometerM=if(clinometer==null)now.clinometerHeightM else parseHeight(clinometer,heightInFeet)
        val laserM=if(laser==null)now.laserHeightM else parseHeight(laser,heightInFeet)
        val e=buildJsonObject{put("session_id",now.id);put("tree_id",now.treeID);put("revision",UUID.randomUUID().toString())
            put("dtape_dbh_cm",JsonPrimitive(a));put("caliper_dbh_cm",JsonPrimitive(b))
            put("height_references_saved",true);put("clinometer_height_m",JsonPrimitive(clinometerM));put("laser_height_m",JsonPrimitive(laserM))}
        val tmp=File.createTempFile(".dbh-refs-",".tmp",root.parentFile)
        try{tmp.outputStream().use{it.write(e.toString().toByteArray(Charsets.UTF_8));it.fd.sync()}
            Files.move(tmp.toPath(),File(dir,"references.json").toPath(),ATOMIC_MOVE,REPLACE_EXISTING)
        }finally{tmp.delete()}
    }
    fun csv(trees:List<Tree>)=buildString{
        append("session_id,tree_id,target_distance_m,measurement_id,recorded_at,auto_status,auto_dbh_cm,sensor_center_distance_m,dtape_dbh_cm,caliper_dbh_cm,legacy_reference_dbh_cm,height_m,metadata_warning,clinometer_height_m,laser_height_m\r\n")
        for(t in trees)for(n in 1..5){val s=t.stations[n]
            val cells=listOf(t.id,t.treeID,n,s?.id,s?.date,s?.status ?: if(t.issue==null)"not_captured" else "unavailable",s?.cm,s?.range,t.tape,t.caliper,t.legacy,t.height,t.issue,t.clinometerHeightM,t.laserHeightM)
            append(cells.joinToString(","){"\"" + (it?.toString()?:"").replace("\"","\"\"") + "\""});append("\r\n")
        }
    }
}
