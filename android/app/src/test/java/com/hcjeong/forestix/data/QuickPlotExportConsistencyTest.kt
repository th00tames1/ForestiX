package com.hcjeong.forestix.data

import com.hcjeong.forestix.common.AreaUnit
import com.hcjeong.forestix.sensors.LogRule
import com.hcjeong.forestix.ui.screens.QuickPlotStats
import java.io.ByteArrayInputStream
import java.util.Locale
import java.util.UUID
import java.util.zip.ZipInputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class QuickPlotExportConsistencyTest {
    @Test fun quickPlotZipMatchesFieldLogAndKeepsPerReadingNotes() {
        val plot = QuickMeasurePlot(name = "Synthetic stand")
        val ringArea = QuickPlotAggregation.SQUARE_METRES_PER_ACRE * 0.2
        val olderRing = reading(MeasureKind.SAMPLING_PLOT, 10.0, plot.id, 1, area = ringArea / 2)
        val ring = reading(MeasureKind.SAMPLING_PLOT, 16.0, plot.id, 2, area = ringArea)
        val dbh = reading(MeasureKind.DBH, 50.0, plot.id, 3, 7, "GF", "Corrected, \"diameter\"")
        val height = reading(MeasureKind.HEIGHT, 10.0, plot.id, 4, 7, "GF", "Top note")
        val heightOnly = reading(MeasureKind.HEIGHT, 20.0, plot.id, 5, 8, "DF")
        val looseDbh = reading(MeasureKind.DBH, 70.0, plot.id, 6, code = "WH", note = "Unlinked diameter")
        val looseHeight = reading(MeasureKind.HEIGHT, 40.0, plot.id, 7, code = "WH", note = "Unlinked height")
        val nonTree = reading(MeasureKind.DISTANCE, 12.0, plot.id, 8, 9, "RA")
        val entries = listOf(nonTree, looseHeight, looseDbh, heightOnly, height, dbh, ring, olderRing)

        val (acres, assumed) = QuickPlotStats.resolvedArea(plot, entries)
        assertEquals(0.2, acres, 1e-10)
        assertFalse(assumed)
        assertEquals(0.3, QuickPlotStats.resolvedArea(plot.copy(acres = 0.3), entries).first, 1e-10)
        val summary = checkNotNull(QuickPlotStats.compute(plot, entries, AreaUnit.ACRE, LogRule.SCRIBNER))
        assertEquals(1, summary.treeCount)
        assertEquals(5.0, summary.tpa, 1e-10)
        assertEquals(15.0, summary.meanHeightM!!, 1e-10)
        assertEquals(mapOf("DF" to 0.5, "GF" to 0.5), summary.speciesMix.associate { it.code to it.share })

        val files = bundle(entries, plot)
        val calculations = files.getValue("Calculations.csv").single()
        assertEquals(summary.treeCount.toString(), calculations.getValue("trees"))
        assertEquals("5.0", calculations.getValue("tpa"))
        assertEquals(String.format(Locale.US, "%.1f", summary.baPerAcre), calculations.getValue("ba_per_acre_ft2"))
        assertEquals(String.format(Locale.US, "%.0f", summary.boardFeetPerAcre), calculations.getValue("bf_per_acre"))
        assertEquals("15.00", calculations.getValue("mean_h_m"))
        assertEquals(listOf("7", "8"), files.getValue("Trees.csv").map { it.getValue("tree_number") })
        assertEquals("Top note\nCorrected, \"diameter\"", files.getValue("Trees.csv").first().getValue("note"))
        val stemRows = files.getValue("Stems.csv").associateBy { it.getValue("id") }
        val heightRows = files.getValue("Heights.csv").associateBy { it.getValue("id") }
        assertEquals(dbh.note, stemRows.getValue(dbh.id.toString()).getValue("note"))
        assertEquals(looseDbh.note, stemRows.getValue(looseDbh.id.toString()).getValue("note"))
        assertEquals(looseHeight.note, heightRows.getValue(looseHeight.id.toString()).getValue("note"))
    }

    @Test fun heightOnlyPlotHasAMeanWithoutInventingDiameterOrVolume() {
        val plot = QuickMeasurePlot(name = "Synthetic heights")
        val entries = listOf(reading(MeasureKind.HEIGHT, 18.0, plot.id, 1, 2))
        val summary = checkNotNull(QuickPlotStats.compute(plot, entries, AreaUnit.ACRE, LogRule.SCRIBNER))
        assertEquals(0, summary.treeCount)
        assertEquals(18.0, summary.meanHeightM!!, 1e-10)
        assertNull(summary.qmdCm)
        assertNull(summary.boardFeetPerAcre)
        val folded = bundle(entries, plot).getValue("Calculations.csv").single()
        assertEquals("18.00", folded.getValue("mean_h_m"))
        assertEquals("", folded.getValue("qmd_cm"))
        assertEquals("", folded.getValue("total_bf"))
    }

    @Test fun scopedExportsNeverIncludeAnotherPlotsRecordsOrMetadata() {
        val default = QuickMeasurePlot(name = "Synthetic default", isDefault = true)
        val active = QuickMeasurePlot(name = "Synthetic A")
        val other = QuickMeasurePlot(name = "Synthetic B")
        val first = reading(MeasureKind.DBH, 36.0, active.id, 1, 1)
        val height = reading(MeasureKind.HEIGHT, 22.0, active.id, 2, 1)
        val second = reading(MeasureKind.DBH, 58.0, other.id, 3, 1)
        val legacy = reading(MeasureKind.DBH, 17.0, null, 4, 1)
        val entries = listOf(legacy, second, height, first)
        val plots = listOf(default, active, other)

        val scoped = QuickMeasureExport.scopedSnapshot(entries, plots, active.id)
        val files = bundle(scoped.entries, scoped.plots)
        assertEquals(5, files.size)
        assertEquals(active.id.toString(), files.getValue("Samples.csv").single().getValue("id"))
        assertEquals(active.id.toString(), files.getValue("Trees.csv").single().getValue("plot_id"))
        assertEquals(first.id.toString(), files.getValue("Stems.csv").single().getValue("id"))
        assertEquals(height.id.toString(), files.getValue("Heights.csv").single().getValue("id"))
        assertEquals(active.id.toString(), files.getValue("Calculations.csv").single().getValue("plot_id"))
        val csv = QuickMeasureExport.buildCsv(scoped.entries, scoped.plots).toString(Charsets.UTF_8)
        assertTrue(csv.contains(first.id.toString()))
        assertTrue(csv.contains(height.id.toString()))
        assertFalse(csv.contains(second.id.toString()))
        assertFalse(csv.contains(legacy.id.toString()))

        val legacyScoped = QuickMeasureExport.scopedSnapshot(entries, plots, default.id)
        val defaultFiles = bundle(legacyScoped.entries, legacyScoped.plots)
        assertEquals(legacy.id.toString(), defaultFiles.getValue("Stems.csv").single().getValue("id"))
        assertEquals(default.id.toString(), defaultFiles.getValue("Calculations.csv").single().getValue("plot_id"))
        val all = QuickMeasureExport.scopedSnapshot(entries, plots, null)
        assertEquals(entries, all.entries)
        assertEquals(plots, all.plots)
        val empty = QuickMeasureExport.scopedSnapshot(entries, plots, UUID.randomUUID())
        assertTrue(empty.entries.isEmpty())
        assertTrue(empty.plots.isEmpty())
    }

    private fun reading(
        kind: MeasureKind, value: Double, plot: UUID?, time: Long, number: Int? = null,
        code: String? = null, note: String? = null, area: Double? = null,
    ) = QuickMeasureEntry(kind = kind, value = value, secondaryValue = area, sigma = null,
        confidenceRaw = "", method = "typed", createdAt = time, treeNumber = number,
        plotID = plot, speciesCode = code, note = note)

    private fun bundle(entries: List<QuickMeasureEntry>, plot: QuickMeasurePlot): Map<String, List<Map<String, String>>> {
        return bundle(entries, listOf(plot))
    }

    private fun bundle(entries: List<QuickMeasureEntry>, plots: List<QuickMeasurePlot>): Map<String, List<Map<String, String>>> {
        val bytes = QuickMeasureExport.buildBundleZip(entries, plots, LogRule.SCRIBNER)
        val files = mutableMapOf<String, List<Map<String, String>>>()
        ZipInputStream(ByteArrayInputStream(bytes)).use { zip ->
            while (true) {
                val member = zip.nextEntry ?: break
                val records = ResearchLog.parseRecords(zip.readBytes().toString(Charsets.UTF_8).removePrefix("\uFEFF"))
                files[member.name] = records.drop(1).map { records.first().zip(it).toMap() }
                zip.closeEntry()
            }
        }
        return files
    }
}
