// CSV + 5-file ZIP bundle export — direct port of exportCSV / exportBundle
// from iOS QuickMeasureHistory.swift. Output columns, RFC-4180 quoting,
// CRLF line endings, and UTF-8 BOM all match the iOS app so spreadsheets
// open identically on either platform.

package com.hcjeong.forestix.data

import com.hcjeong.forestix.sensors.LogRule
import com.hcjeong.forestix.sensors.VolumeConversion
import com.hcjeong.forestix.common.SpeciesNameLookup
import java.io.ByteArrayOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlin.math.sqrt

/** Quick plot identity and statistics shared by Field Log and the ZIP. */
internal object QuickPlotAggregation {
    data class NumberedTree(val number: Int, val readings: List<QuickMeasureEntry>) {
        val dbhCm get() = readings.firstOrNull { it.kind == MeasureKind.DBH }?.value
        val heightM get() = readings.firstOrNull { it.kind == MeasureKind.HEIGHT }?.value
        val speciesCode get() = readings.firstNotNullOfOrNull { it.speciesCode?.trim()?.takeIf(String::isNotEmpty) } ?: ""
    }

    fun numberedTrees(entries: List<QuickMeasureEntry>): List<NumberedTree> = entries.asSequence()
        .filter { it.kind == MeasureKind.DBH || it.kind == MeasureKind.HEIGHT || it.kind == MeasureKind.CROWN }
        .mapNotNull { reading -> reading.treeAddress()?.let { it to reading } }
        .groupBy({ it.first }, { it.second }).entries
        .sortedWith(compareBy({ it.key.plotID?.toString().orEmpty() }, { it.key.number }))
        .map { NumberedTree(it.key.number, it.value) }

    fun meanHeight(trees: List<NumberedTree>): Double? =
        trees.mapNotNull { it.heightM }.takeIf { it.isNotEmpty() }?.average()

    const val ASSUMED_ACRES = 0.1
    const val MINIMUM_ACRES = 0.05
    const val SQUARE_METRES_PER_ACRE = 4046.8564224

    fun divisorAcres(acres: Double?) = maxOf(acres ?: ASSUMED_ACRES, MINIMUM_ACRES)

    fun resolvedArea(plot: QuickMeasurePlot, entries: List<QuickMeasureEntry>): Pair<Double, Boolean> {
        val typed = plot.acres
        if (typed != null && typed.isFinite() && typed > 0) return divisorAcres(typed) to false
        val squareMetres = entries.asSequence().filter {
            it.kind == MeasureKind.SAMPLING_PLOT && it.secondaryValue?.let { area -> area.isFinite() && area > 0 } == true
        }.maxByOrNull { it.createdAt }?.secondaryValue
        return if (squareMetres != null) divisorAcres(squareMetres / SQUARE_METRES_PER_ACRE) to false
        else ASSUMED_ACRES to true
    }
}

object QuickMeasureExport {

    internal data class Snapshot(val entries: List<QuickMeasureEntry>, val plots: List<QuickMeasurePlot>)

    /** Use the same legacy default-plot membership as the visible Field Log. */
    internal fun scopedSnapshot(
        entries: List<QuickMeasureEntry>, plots: List<QuickMeasurePlot>, plotID: UUID?,
    ): Snapshot {
        if (plotID == null) return Snapshot(entries, plots)
        val defaultPlot = plots.firstOrNull { it.isDefault }?.id
        return Snapshot(entries.filter { (it.plotID ?: defaultPlot) == plotID }, plots.filter { it.id == plotID })
    }

    private val BOM = byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte())

    private fun isoStamp(epochMs: Long): String {
        val fmt = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ssXXX", Locale.US)
        return fmt.format(Date(epochMs))
    }

    /// RFC-4180 field quoting: wrap in quotes, double embedded quotes.
    private fun csv(s: String): String = "\"" + s.replace("\"", "\"\"") + "\""

    private fun fmt(v: Double, p: Int = 3) = String.format(Locale.US, "%.${p}f", v)

    // MARK: - Single-file CSV ------------------------------------------------

    fun buildCsv(entries: List<QuickMeasureEntry>, plots: List<QuickMeasurePlot>): ByteArray {
        val headers = listOf(
            "id", "timestamp", "plot", "tree", "tree_name", "kind",
            // "truth" sits beside the value it is the truth OF, in the same
            // unit ("value_unit"); blank means none was ever entered.
            "value", "value_unit", "truth",
            "secondary_value", "secondary_unit",
            "sigma", "sigma_unit",
            "species", "position", "damage", "note",
            "confidence", "method",
            "latitude", "longitude", "photo",
            "capture_mode",
            // Where latitude/longitude came from ("gpsSingle" for a device
            // fix, "manual" for one the cruiser typed). Without it a
            // hand-entered coordinate exported exactly like a satellite one.
            "position_source",
            // The same idea one column over: "typed" for a truth entered
            // against this reading, "capture" for one recovered from a
            // raw-capture manifest and matched to it. Blank means no truth.
            // The accuracy work must be able to drop the matched ones and
            // still have a corpus, so the distinction cannot live only in a
            // commit message. LAST column, and APPENDED rather than inserted
            // beside "truth", matching the iOS exporter so the two platforms'
            // CSVs diff clean and an existing reader still lines up.
            "truth_source",
            // Qualifies "timestamp", and the only one of the four that is
            // never blank: every reading has a time. "device" is the clock at
            // the moment the reading was recorded; "typed" is a time the
            // cruiser set by hand from a notebook. The analysis joins on time —
            // across phones, to raw-capture manifests, and for
            // live-vs-superseded — so it must be able to see which timestamps
            // are claims about the past.
            "time_source",
            "measurement_id",
            "species_common_name", "species_scientific_name",
        )
        val sb = StringBuilder()
        sb.append(headers.joinToString(",") { csv(it) }).append("\r\n")

        for (e in entries) {
            val sigma = e.sigma?.let { fmt(it) } ?: ""
            val plotName = e.plotID?.let { id -> plots.firstOrNull { it.id == id }?.name } ?: ""
            val secVal = e.secondaryValue?.let { fmt(it) } ?: ""
            val row = listOf(
                e.id.toString(),
                isoStamp(e.createdAt),
                plotName,
                e.treeNumber?.toString() ?: "",
                e.treeName ?: "",
                e.kind.raw,
                fmt(e.value),
                e.valueUnit,
                e.truth?.let { fmt(it) } ?: "",
                secVal,
                if (e.secondaryValue == null) "" else e.secondaryValueUnit,
                sigma,
                if (e.sigma == null) "" else e.sigmaUnit,
                e.speciesCode ?: "",
                e.position?.raw ?: "",
                e.damageCodes.joinToString("|"),
                e.note ?: "",
                e.confidenceRaw,
                e.method,
                e.latitude?.let { String.format(java.util.Locale.US, "%.6f", it) } ?: "",
                e.longitude?.let { String.format(java.util.Locale.US, "%.6f", it) } ?: "",
                e.photoPath ?: "",
                e.captureMode ?: "",
                e.positionRecordedSource ?: "",
                e.truthRecordedSource ?: "",
                e.timeRecordedSource,
                e.measurementId ?: "",
                e.speciesCode?.let { SpeciesNameLookup.record(it)?.commonName } ?: "",
                e.speciesCode?.let { SpeciesNameLookup.record(it)?.scientificName } ?: "",
            ).joinToString(",") { csv(it) }
            sb.append(row).append("\r\n")
        }
        return BOM + sb.toString().toByteArray(Charsets.UTF_8)
    }

    // MARK: - 5-file ZIP bundle ----------------------------------------------

    fun buildBundleZip(
        entries: List<QuickMeasureEntry>,
        plots: List<QuickMeasurePlot>,
        logRule: LogRule,
        includeBoardFeet: Boolean = true,
    ): ByteArray {
        // Same default-plot fallback as Field Log for legacy readings.
        val defaultPlotId = plots.firstOrNull { it.isDefault }?.id
        val byPlot = entries.groupBy { it.plotID ?: defaultPlotId }

        // -- Samples.csv --
        val samples = StringBuilder("id,name,unit,acres,type,baf_ft2_ac,radius_ft,created\r\n")
        for (p in plots) {
            samples.append(
                listOf(
                    p.id.toString(), p.name, p.unitName,
                    p.acres?.let { fmt(it) } ?: "",
                    p.typeRaw,
                    p.baf?.let { String.format(Locale.US, "%.0f", it) } ?: "",
                    p.radiusFt?.let { String.format(Locale.US, "%.1f", it) } ?: "",
                    isoStamp(p.createdAt),
                ).joinToString(",") { csv(it) }
            ).append("\r\n")
        }

        // -- Trees.csv (one numbered tree per plot) --
        val trees = StringBuilder("plot_id,plot,tree_number,tree_name,species,damage,note,species_common_name,species_scientific_name\r\n")
        for (tree in QuickPlotAggregation.numberedTrees(entries)) {
            val group = tree.readings
            val any = group.first()
            val plotName = any.plotID?.let { id -> plots.firstOrNull { it.id == id }?.name } ?: ""
            val species = tree.speciesCode
            val dmg = group.flatMap { it.damageCodes }.distinct().sorted().joinToString("|")
            val note = group.mapNotNull { it.note?.trim()?.takeIf(String::isNotEmpty) }.joinToString("\n")
            // Any one reading on the tree carries the name; take the first
            // that has one rather than `any`'s, which may be a later
            // re-measurement recorded before the name existed.
            val name = group.mapNotNull { it.treeName }.firstOrNull() ?: ""
            trees.append(
                listOf(
                    any.plotID?.toString() ?: "", plotName,
                    tree.number.toString(), name, species, dmg, note,
                    SpeciesNameLookup.record(species)?.commonName ?: "",
                    SpeciesNameLookup.record(species)?.scientificName ?: "",
                ).joinToString(",") { csv(it) }
            ).append("\r\n")
        }

        // -- Stems.csv (per DBH) --
        // `note` trails the existing columns and preserves measurement-level
        // text. truth_source qualifies truth_cm — "typed" here, "capture" when the value was
        // recovered from a raw-capture manifest and matched to this stem;
        // blank when there is no truth. time_source qualifies "timestamp" and
        // is never blank — "device" for the clock, "typed" for a time set by
        // hand.
        val stems = StringBuilder("id,plot_id,tree_number,timestamp,dbh_cm,truth_cm,sigma_mm,position,confidence,method,capture_mode,truth_source,time_source,measurement_id,note\r\n")
        for (e in entries.filter { it.kind == MeasureKind.DBH }) {
            stems.append(
                listOf(
                    e.id.toString(), e.plotID?.toString() ?: "",
                    e.treeNumber?.toString() ?: "", isoStamp(e.createdAt),
                    fmt(e.value), e.truth?.let { fmt(it) } ?: "",
                    e.sigma?.let { fmt(it) } ?: "",
                    e.position?.raw ?: "", e.confidenceRaw, e.method,
                    e.captureMode ?: "",
                    e.truthRecordedSource ?: "",
                    e.timeRecordedSource,e.measurementId ?: "", e.note ?: "",
                ).joinToString(",") { csv(it) }
            ).append("\r\n")
        }

        // -- Heights.csv (per Height) --
        // `note` trails the existing columns — see Stems.csv.
        val heights = StringBuilder("id,plot_id,tree_number,timestamp,height_m,truth_m,sigma_m,confidence,method,truth_source,time_source,measurement_id,note\r\n")
        for (e in entries.filter { it.kind == MeasureKind.HEIGHT }) {
            heights.append(
                listOf(
                    e.id.toString(), e.plotID?.toString() ?: "",
                    e.treeNumber?.toString() ?: "", isoStamp(e.createdAt),
                    fmt(e.value), e.truth?.let { fmt(it) } ?: "",
                    e.sigma?.let { fmt(it) } ?: "",
                    e.confidenceRaw, e.method,
                    e.truthRecordedSource ?: "",
                    e.timeRecordedSource,e.measurementId ?: "", e.note ?: "",
                ).joinToString(",") { csv(it) }
            ).append("\r\n")
        }

        // -- Calculations.csv (per-plot summary) --
        val calcs = StringBuilder("plot_id,plot,trees,ba_per_acre_ft2,tpa,qmd_cm,mean_h_m,total_bf,bf_per_acre,log_rule\r\n")
        for (p in plots) {
            val plotEntries = byPlot[p.id] ?: continue
            val plotTrees = QuickPlotAggregation.numberedTrees(plotEntries)
            val dbhTrees = plotTrees.mapNotNull { it.dbhCm }
            val meanHeight = QuickPlotAggregation.meanHeight(plotTrees)
            if (dbhTrees.isEmpty() && meanHeight == null) continue
            val acres = QuickPlotAggregation.resolvedArea(p, plotEntries).first
            val baFt2 = dbhTrees.sumOf { dbh ->
                val inches = dbh / 2.54
                0.005454 * inches * inches
            }
            val baPerAcre = baFt2 / acres
            val tpa = dbhTrees.size / acres
            val qmd = if (dbhTrees.isEmpty()) null else sqrt(dbhTrees.sumOf { it * it } / dbhTrees.size)
            var bfTotal = 0.0
            if (includeBoardFeet) for (tree in plotTrees) {
                val dbh = tree.dbhCm ?: continue
                val h = tree.heightM ?: continue
                val bf = VolumeConversion.boardFeet(dbh, h, logRule) ?: continue
                bfTotal += bf
            }
            val bfPerAcre = if (bfTotal > 0) String.format(Locale.US, "%.0f", bfTotal / acres) else ""
            calcs.append(
                listOf(
                    p.id.toString(), p.name, dbhTrees.size.toString(),
                    String.format(Locale.US, "%.1f", baPerAcre),
                    String.format(Locale.US, "%.1f", tpa),
                    qmd?.let { String.format(Locale.US, "%.2f", it) } ?: "",
                    meanHeight?.let { String.format(Locale.US, "%.2f", it) } ?: "",
                    if (bfTotal > 0) String.format(Locale.US, "%.0f", bfTotal) else "",
                    bfPerAcre, if (includeBoardFeet) logRule.name.lowercase() else "",
                ).joinToString(",") { csv(it) }
            ).append("\r\n")
        }

        fun payload(s: String) = BOM + s.toString().toByteArray(Charsets.UTF_8)
        val out = ByteArrayOutputStream()
        ZipOutputStream(out).use { zip ->
            mapOf(
                "Samples.csv" to samples,
                "Trees.csv" to trees,
                "Stems.csv" to stems,
                "Heights.csv" to heights,
                "Calculations.csv" to calcs,
            ).forEach { (name, body) ->
                zip.putNextEntry(ZipEntry(name))
                zip.write(payload(body.toString()))
                zip.closeEntry()
            }
        }
        return out.toByteArray()
    }
}
