package com.hcjeong.forestix.ui.screens.cruise

import com.hcjeong.forestix.data.SettingsSnapshot
import com.hcjeong.forestix.data.cruise.BreastHeightConvention
import com.hcjeong.forestix.data.cruise.Plot
import com.hcjeong.forestix.data.cruise.PositionSource
import com.hcjeong.forestix.data.cruise.PositionTier
import com.hcjeong.forestix.data.cruise.Project
import com.hcjeong.forestix.data.cruise.UnitSystem
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class CruiseActivePlotTest {
    @Test fun onlyTheExplicitCurrentProjectPlotIsActive() {
        val project = Project(
            id = UUID.randomUUID(), name = "Synthetic cruise", description = "", owner = "",
            createdAt = 1, updatedAt = 2, units = UnitSystem.METRIC,
            breastHeightConvention = BreastHeightConvention.UPHILL, slopeCorrection = true,
            lidarBiasMm = 0f, depthNoiseMm = 5f, dbhCorrectionAlpha = 0f,
            dbhCorrectionBeta = 1f, vioDriftFraction = 0.02f,
        )
        val first = plot(project.id, 1)
        val second = plot(project.id, 2)
        val elsewhere = plot(UUID.randomUUID(), 3)
        val state = CruiseModeState().apply {
            data = CruiseData(project, listOf(second, first, elsewhere), emptyMap())
        }
        val settings = SettingsSnapshot(cruiseProjectId = project.id.toString())

        assertNull(state.activePlot(settings))
        assertEquals(first.id, state.activePlot(settings.copy(cruisePlotId = first.id.toString()))?.id)
        assertNull(state.activePlot(settings.copy(cruisePlotId = elsewhere.id.toString())))

        // Even before the old pointer is cleared, the finish must not pick Plot 2.
        state.data = state.data.copy(plots = listOf(second, first.copy(closedAt = 3)))
        assertNull(state.activePlot(settings.copy(cruisePlotId = first.id.toString())))
        assertEquals(second.id, state.activePlot(settings.copy(cruisePlotId = second.id.toString()))?.id)
    }

    private fun plot(projectId: UUID, number: Int) = Plot(
        id = UUID.randomUUID(), projectId = projectId, plannedPlotId = null, plotNumber = number,
        centerLat = 1.0, centerLon = 1.0, positionSource = PositionSource.GPS_SINGLE,
        positionTier = PositionTier.B, gpsNSamples = 1, gpsMedianHAccuracyM = 1f,
        gpsSampleStdXyM = 0f, offsetWalkM = null, slopeDeg = 0f, aspectDeg = 0f,
        plotAreaAcres = 0.1f, startedAt = number.toLong(), closedAt = null, closedBy = null,
        notes = "Synthetic note", coverPhotoPath = null, panoramaPath = null,
    )
}
