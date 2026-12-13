// Room persistence backing QuickMeasureHistory. The iOS app uses a
// UserDefaults cache + append-only JSONL sidecar; Room gives us the same
// durability guarantee (survives process death, queryable) with less
// hand-rolled file plumbing. Entries are stored newest-first at the query
// layer via `ORDER BY createdAt DESC`.

package com.hcjeong.forestix.data

import androidx.room.Dao
import androidx.room.Database
import androidx.room.Entity
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.PrimaryKey
import androidx.room.Query
import androidx.room.Transaction
import androidx.room.RoomDatabase
import androidx.room.TypeConverter
import androidx.room.TypeConverters
import kotlinx.coroutines.flow.Flow
import java.util.UUID

@Entity(tableName = "entries")
data class EntryRow(
    @PrimaryKey val id: String,
    val kind: String,
    val value: Double,
    val secondaryValue: Double?,
    val sigma: Double?,
    val confidenceRaw: String,
    val method: String,
    val createdAt: Long,
    val treeNumber: Int?,
    val treeName: String?,
    val plotID: String?,
    val speciesCode: String?,
    val position: String?,
    val damageCodes: String,   // pipe-joined
    val note: String?,
    val latitude: Double?,
    val longitude: Double?,
    val photoPath: String?,
    val captureMode: String?,
    val truth: Double?,
    val truthSource: String?,
    val truthUnit: String?,
    val positionSource: String?,
    val timeSource: String?,
    val measurementId: String? = null,
) {
    fun toDomain() = QuickMeasureEntry(
        id = UUID.fromString(id),
        kind = MeasureKind.fromRaw(kind),
        value = value,
        secondaryValue = secondaryValue,
        sigma = sigma,
        confidenceRaw = confidenceRaw,
        method = method,
        createdAt = createdAt,
        treeNumber = treeNumber,
        treeName = treeName,
        plotID = plotID?.let { UUID.fromString(it) },
        speciesCode = speciesCode,
        position = StemPosition.fromRaw(position),
        damageCodes = if (damageCodes.isEmpty()) emptyList() else damageCodes.split("|"),
        note = note,
        latitude = latitude,
        longitude = longitude,
        photoPath = photoPath,
        captureMode = captureMode,
        truth = truth,
        truthSource = truthSource,
        truthUnit = truthUnit,
        positionSource = positionSource,
        timeSource = timeSource,
        measurementId = measurementId,
    )

    companion object {
        fun from(e: QuickMeasureEntry) = EntryRow(
            id = e.id.toString(),
            kind = e.kind.raw,
            value = e.value,
            secondaryValue = e.secondaryValue,
            sigma = e.sigma,
            confidenceRaw = e.confidenceRaw,
            method = e.method,
            createdAt = e.createdAt,
            treeNumber = e.treeNumber,
            treeName = e.treeName,
            plotID = e.plotID?.toString(),
            speciesCode = e.speciesCode,
            position = e.position?.raw,
            damageCodes = e.damageCodes.joinToString("|"),
            note = e.note,
            latitude = e.latitude,
            longitude = e.longitude,
            photoPath = e.photoPath,
            captureMode = e.captureMode,
            truth = e.truth,
            truthSource = e.truthSource,
            truthUnit = e.truthUnit,
            positionSource = e.positionSource,
            timeSource = e.timeSource,
            measurementId = e.measurementId,
        )
    }
}

@Entity(tableName = "plots")
data class PlotRow(
    @PrimaryKey val id: String,
    val name: String,
    val unitName: String,
    val acres: Double?,
    val typeRaw: String,
    val baf: Double?,
    val radiusFt: Double?,
    val parentPlotID: String?,
    val nestedKind: String?,
    val createdAt: Long,
    val isDefault: Boolean,
) {
    fun toDomain() = QuickMeasurePlot(
        id = UUID.fromString(id),
        name = name,
        unitName = unitName,
        acres = acres,
        typeRaw = typeRaw,
        baf = baf,
        radiusFt = radiusFt,
        parentPlotID = parentPlotID?.let { UUID.fromString(it) },
        nestedKind = nestedKind,
        createdAt = createdAt,
        isDefault = isDefault,
    )

    companion object {
        fun from(p: QuickMeasurePlot) = PlotRow(
            id = p.id.toString(),
            name = p.name,
            unitName = p.unitName,
            acres = p.acres,
            typeRaw = p.typeRaw,
            baf = p.baf,
            radiusFt = p.radiusFt,
            parentPlotID = p.parentPlotID?.toString(),
            nestedKind = p.nestedKind,
            createdAt = p.createdAt,
            isDefault = p.isDefault,
        )
    }
}

data class FieldQuickExportSnapshot(val entries:List<EntryRow>,val plots:List<PlotRow>)

@Dao
interface QuickMeasureDao {
    @Transaction
    suspend fun fieldStudySnapshot():FieldQuickExportSnapshot = FieldQuickExportSnapshot(allEntries(),allPlots())
    @Transaction
    suspend fun saveCapturedEntry(row: EntryRow, replacing: Boolean, defaultPlotId: String?, capacity: Int,
        expectedReplacements:List<com.hcjeong.forestix.data.fieldstudy.FieldQuickReplacementSnapshot>?=null): List<EntryRow> {
        val all=allEntries()
        val superseded=QuickCaptureReplacement.rows(all,row,replacing,defaultPlotId)
        QuickCaptureReplacement.validate(superseded,expectedReplacements)
        all.firstOrNull{it.id==row.id}?.let{old->
            if(old!=row)throw com.hcjeong.forestix.data.fieldstudy.FieldStudyException("conflict","Captured result UUID already exists")
            return emptyList()
        }
        superseded.forEach { deleteEntry(it.id) }
        upsertEntry(row)
        // capacity is an advisory UI threshold, never a storage eviction rule.
        return superseded
    }
    @Query("SELECT * FROM entries ORDER BY createdAt DESC")
    fun observeEntries(): Flow<List<EntryRow>>

    @Query("SELECT * FROM entries ORDER BY createdAt DESC")
    suspend fun allEntries(): List<EntryRow>

    @Query("SELECT * FROM entries WHERE id = :id COLLATE NOCASE")
    suspend fun resultSaveRows(id: String): List<EntryRow>

    @Query("SELECT * FROM entries WHERE id COLLATE NOCASE IN (:ids)")
    suspend fun resultSaveRowsForIds(ids: List<String>): List<EntryRow>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsertEntry(row: EntryRow)

    /** Quick Edit may change the tree species and the primary reading together. A
     * removed or independently edited primary must not be resurrected by upsert. */
    @Transaction
    suspend fun saveTreeReadingEdit(original: QuickMeasureEntry, typedValue: Double?, note: String?,
                                    changeSpecies: Boolean, speciesCode: String?) {
        val current = allEntries().map { it.toDomain() }
        val next = editQuickTreeReadings(current, original, typedValue, note, changeSpecies, speciesCode)
        current.zip(next).forEach { (before, after) ->
            if (before != after) upsertEntry(EntryRow.from(after))
        }
    }

    @Query("DELETE FROM entries WHERE id = :id")
    suspend fun deleteEntry(id: String)

    @Query("DELETE FROM entries WHERE id COLLATE NOCASE IN (:ids)")
    suspend fun deleteFieldLogReadingsById(ids: List<String>): Int

    /** Permanently remove only the readings confirmed from the current log.
     * Plot rows, attached images and raw capture bundles are untouched. */
    @Transaction
    suspend fun deleteFieldLogReadings(expected: List<QuickMeasureEntry>): List<QuickMeasureEntry> {
        val current = allEntries().map { it.toDomain() }.associateBy { it.id }
        verifyFieldLogDeleteSelection(expected, QuickMeasureEntry::id) { current[it] }
        // Stay below SQLite's host-parameter limit even on older devices.
        for (chunk in expected.chunked(500)) {
            if (deleteFieldLogReadingsById(chunk.map { it.id.toString() }) != chunk.size) {
                throw FieldLogDeleteConflict()
            }
        }
        return allEntries().map { it.toDomain() }
    }

    @Query("DELETE FROM entries")
    suspend fun clearEntries()

    @Query("UPDATE entries SET plotID = :newPlot WHERE plotID = :oldPlot")
    suspend fun rehomeEntries(oldPlot: String, newPlot: String?)

    /// Re-home a NAMED set of readings — the cruiser's own move (see
    /// ui/screens/QuickMove.kt). One statement, so a tree's diameter and its
    /// height land together rather than as two writes with a window between
    /// them in which half the stem has moved. Returns rows updated.
    @Query("UPDATE entries SET plotID = :newPlot WHERE id IN (:ids)")
    suspend fun moveEntriesToPlot(ids: List<String>, newPlot: String): Int

    @Query("SELECT * FROM plots ORDER BY createdAt DESC")
    fun observePlots(): Flow<List<PlotRow>>

    @Query("SELECT * FROM plots")
    suspend fun allPlots(): List<PlotRow>

    @Insert(onConflict = OnConflictStrategy.REPLACE)
    suspend fun upsertPlot(row: PlotRow)

    @Query("DELETE FROM plots WHERE id = :id")
    suspend fun deletePlot(id: String)
}

class Converters {
    @TypeConverter fun boolToInt(b: Boolean) = if (b) 1 else 0
    @TypeConverter fun intToBool(i: Int) = i != 0
}

/// v2: capture context columns (latitude/longitude/photoPath) for the
/// map-home feature — additive, migrated in place so field data survives.
val QUICK_MEASURE_MIGRATION_1_2 = object : androidx.room.migration.Migration(1, 2) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN latitude REAL")
        db.execSQL("ALTER TABLE entries ADD COLUMN longitude REAL")
        db.execSQL("ALTER TABLE entries ADD COLUMN photoPath TEXT")
    }
}

/// v3: DBH capture-mode tag ("auto" / "manual" edge-bracket) — additive;
/// null for older rows and for non-DBH kinds.
val QUICK_MEASURE_MIGRATION_2_3 = object : androidx.room.migration.Migration(2, 3) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN captureMode TEXT")
    }
}

/// v4: the cruiser's name for the tree ("Plot3-T07") — additive and
/// nullable; a null reads as the "#<treeNumber>" the log always showed, so
/// nothing recorded before naming existed changes appearance.
val QUICK_MEASURE_MIGRATION_3_4 = object : androidx.room.migration.Migration(3, 4) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN treeName TEXT")
    }
}

/// v5: the hand-measured ground truth typed against a reading — additive
/// and nullable, so every row written before the field existed reads back
/// as "no truth entered" rather than as a measured zero.
val QUICK_MEASURE_MIGRATION_4_5 = object : androidx.room.migration.Migration(4, 5) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN truth REAL")
    }
}

/// v6: where the reading's coordinate came from — additive and nullable.
/// Null on every existing row, which is not an unknown: until the field log
/// let a coordinate be typed, the Accept-time GPS snapshot was the only
/// writer of latitude/longitude, so an unlabelled located row IS a device
/// fix. `QuickMeasureEntry.positionRecordedSource` holds that rule.
val QUICK_MEASURE_MIGRATION_5_6 = object : androidx.room.migration.Migration(5, 6) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN positionSource TEXT")
    }
}

/// v7: how a ground truth came to sit on the reading — additive and
/// nullable. Null on every existing row, which is not an unknown: until the
/// recovery pass existed, the only writer of `truth` was a number typed
/// against the reading itself, so an unlabelled truth IS a typed one.
/// `QuickMeasureEntry.truthRecordedSource` holds that rule.
val QUICK_MEASURE_MIGRATION_6_7 = object : androidx.room.migration.Migration(6, 7) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN truthSource TEXT")
    }
}

/// v8: the unit a ground truth was TYPED in — additive and nullable. Null on
/// every existing row, and here null is not an unknown either: it is the marker
/// TruthUnitRepair reads as "typed before the field could record a unit", which
/// is the whole reason those values were stored at the wrong scale. Stamping
/// the unit is what stops a repaired value from being repaired twice.
val QUICK_MEASURE_MIGRATION_7_8 = object : androidx.room.migration.Migration(7, 8) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN truthUnit TEXT")
    }
}

/// v9: how a reading's `createdAt` came to be what it is — additive and
/// nullable. Null on every existing row, and here null is not an unknown
/// either: until the record sheet could set a time, nothing but the clock ever
/// wrote one, so an unlabelled time IS a device-stamped one.
/// `QuickMeasureEntry.timeRecordedSource` holds that rule.
val QUICK_MEASURE_MIGRATION_8_9 = object : androidx.room.migration.Migration(8, 9) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN timeSource TEXT")
    }
}

/** Additive identity provenance only. Existing rows remain null and every
 * existing measurement/value/unit column is left untouched. */
val QUICK_MEASURE_MIGRATION_9_10 = object : androidx.room.migration.Migration(9, 10) {
    override fun migrate(db: androidx.sqlite.db.SupportSQLiteDatabase) {
        db.execSQL("ALTER TABLE entries ADD COLUMN measurementId TEXT")
    }
}

@Database(entities = [EntryRow::class, PlotRow::class], version = 10, exportSchema = false)
@TypeConverters(Converters::class)
abstract class ForestixDatabase : RoomDatabase() {
    abstract fun dao(): QuickMeasureDao
}
