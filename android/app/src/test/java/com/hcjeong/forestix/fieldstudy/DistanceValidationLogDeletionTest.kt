package com.hcjeong.forestix.fieldstudy

import com.hcjeong.forestix.data.FieldLogDeleteConflict
import com.hcjeong.forestix.data.fieldstudy.DistanceValidationLog
import java.io.File
import java.nio.file.Files
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

class DistanceValidationLogDeletionTest {
    @Test fun removedRunDisappearsFromLogAndCsvButRetainsNativeEvidence() {
        val parent = Files.createTempDirectory("forestix-log-delete-test-").toFile()
        val root = File(parent, "dbh-distance-validation")
        try {
            val remove = station(root, "selected")
            val keep = station(root, "other")
            val photo = File(root, "$remove/1m/shutter.jpg").apply { writeBytes(byteArrayOf(1, 2, 3)) }
            val raw = File(root, "$remove/1m/raw.bin").apply { writeBytes(byteArrayOf(2, 3, 4)) }
            val originalStation = File(root, "$remove/1m/station.json").readBytes()
            val row = DistanceValidationLog.list(root).single { it.id == remove }
            DistanceValidationLog.deleteFromLog(listOf(row), root)
            val exportRows = DistanceValidationLog.list(root)
            assertEquals(listOf(keep), exportRows.map { it.id })
            assertFalse(DistanceValidationLog.csv(exportRows).contains(remove))
            assertArrayEquals(byteArrayOf(1, 2, 3), photo.readBytes())
            assertArrayEquals(byteArrayOf(2, 3, 4), raw.readBytes())
            assertArrayEquals(originalStation, File(root, "$remove/1m/station.json").readBytes())
        } finally { parent.deleteRecursively() }
    }

    @Test fun staleValidationSnapshotLeavesEverySelectedRunVisible() {
        val parent = Files.createTempDirectory("forestix-log-stale-test-").toFile()
        val root = File(parent, "dbh-distance-validation")
        try {
            val first = station(root, "first")
            station(root, "second")
            val rows = DistanceValidationLog.list(root)
            DistanceValidationLog.update(rows.single { it.id == first }, "26.0", "", root)
            assertThrows(FieldLogDeleteConflict::class.java) { DistanceValidationLog.deleteFromLog(rows, root) }
            assertEquals(rows.map { it.id }.toSet(), DistanceValidationLog.list(root).map { it.id }.toSet())
            assertFalse(File(root, DistanceValidationLog.DELETED_INDEX).exists())
        } finally { parent.deleteRecursively() }
    }

    private fun station(root: File, label: String): String {
        val id = UUID.randomUUID().toString()
        val dir = File(root, "$id/1m").apply { check(mkdirs()) }
        File(dir, "station.json").writeText("""{"session_id":"$id","tree_id":"$label",
            "target_distance_m":1,"measurement_id":"${UUID.randomUUID()}",
            "recorded_at":"2026-01-02T10:00:00Z","auto_status":"measured","auto_dbh_cm":28.0}""")
        return id
    }
}
