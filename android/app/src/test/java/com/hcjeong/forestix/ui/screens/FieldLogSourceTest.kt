package com.hcjeong.forestix.ui.screens

import com.hcjeong.forestix.data.MeasureKind
import com.hcjeong.forestix.data.QuickMeasureEntry
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Test

class FieldLogSourceTest {
    @Test fun plotIdsCannotCrossBetweenSources() {
        val id = UUID.randomUUID()
        assertEquals(FieldLogScope.AllQuick, FieldLogScope.QuickPlot(id).allInSource)
        assertEquals(FieldLogScope.AllCruise, FieldLogScope.CruisePlot(id).allInSource)
        assertEquals(FieldLogScope.AllCruise, FieldLogScope.CruiseProject(id).allInSource)
        assertNotEquals(FieldLogScope.QuickPlot(id), FieldLogScope.CruisePlot(id))
    }

    @Test fun onlyCruiseHeadingsIncludeAProject() {
        val quick = FieldLogSection(id = "fixture", projectLabel = null, plotLabel = "Plot 2", measuredAt = 0)
        assertEquals("Plot 2", quick.heading)
        assertEquals("Stand A · Plot 2", quick.copy(projectLabel = "Stand A").heading)
    }

    @Test fun newestMeasurementMovesAnOldTreeUpWithoutChangingItsOriginalTime() {
        val plot = UUID.randomUUID()
        fun reading(kind: MeasureKind, number: Int, time: Long) = QuickMeasureEntry(
            kind = kind, value = 31.0, sigma = null, confidenceRaw = "", method = "typed",
            treeNumber = number, plotID = plot, createdAt = time)
        val diameter = reading(MeasureKind.DBH, 1, 10)
        val other = reading(MeasureKind.DBH, 2, 20)
        val latest = reading(MeasureKind.HEIGHT, 1, 30)
        val backdated = reading(MeasureKind.HEIGHT, 1, 5)
        val rows = fieldLogRows(listOf(backdated, other, latest, diameter))
        assertEquals(listOf(1, 2), rows.map { it.treeNumber })
        assertEquals(latest.id, rows.first().height?.id)
        assertEquals(30L, rows.first().latestMeasurementAt)
        assertEquals(5L, rows.first().measuredAt)
    }
}
