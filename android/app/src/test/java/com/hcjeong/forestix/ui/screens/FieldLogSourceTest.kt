package com.hcjeong.forestix.ui.screens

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
}
