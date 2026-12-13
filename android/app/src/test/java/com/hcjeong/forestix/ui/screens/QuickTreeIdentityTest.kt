package com.hcjeong.forestix.ui.screens

import com.hcjeong.forestix.data.MeasureKind
import com.hcjeong.forestix.data.QuickMeasureEntry
import com.hcjeong.forestix.data.QuickTreeAddress
import com.hcjeong.forestix.data.editQuickTreeReadings
import com.hcjeong.forestix.data.preferredQuickTreeFix
import com.hcjeong.forestix.ui.PendingTreeNumber
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

class QuickTreeIdentityTest {
    private val plotA = UUID.randomUUID()
    private val plotB = UUID.randomUUID()

    private fun reading(kind: MeasureKind, plot: UUID?, lat: Double?, number: Int? = 7) = QuickMeasureEntry(
        kind = kind, value = 21.125, sigma = 0.8, confidenceRaw = "yellow", method = "synthetic",
        treeNumber = number, plotID = plot, speciesCode = "DF", latitude = lat,
        longitude = lat?.let { -123.0 }, note = "original", truth = 21.5,
        photoPath = "synthetic.jpg", positionSource = "manual", timeSource = "typed",
    )

    @Test fun mapAndFieldLogDoNotMixPlotsAndUseTheSameTreePosition() {
        val dbh = reading(MeasureKind.DBH, plotA, 45.0)
        val height = reading(MeasureKind.HEIGHT, plotA, 45.001)
        val crown = reading(MeasureKind.CROWN, plotA, null)
        val otherHeight = reading(MeasureKind.HEIGHT, plotB, 43.0)
        val loose = reading(MeasureKind.DISTANCE, plotA, 44.0, number = null)
        val otherLoose = reading(MeasureKind.DISTANCE, plotA, 44.001, number = null)
        val entries = listOf(otherHeight, height, crown, dbh, loose, otherLoose)
        val pins = buildTreePins(entries)
        assertEquals(4, pins.map { it.id }.toSet().size)
        val first = pins.single { it.address == QuickTreeAddress(plotA, 7) }
        val second = pins.single { it.address == QuickTreeAddress(plotB, 7) }
        assertEquals(listOf(height, crown, dbh), first.entries)
        assertEquals(listOf(otherHeight), second.entries)
        assertEquals(45.0, first.coordinate.latitude, 0.0)
        assertEquals(43.0, second.coordinate.latitude, 0.0)
        val details = fieldLogRows(entries).single { it.id == fieldLogTreeRowId(plotA, 7) }
        assertEquals(dbh, preferredQuickTreeFix(details.entries))
        assertEquals(2, pins.count { it.address == null })
    }

    @Test fun speciesEditIsTreeWideAndPreservesTheOtherFields() {
        val dbh = reading(MeasureKind.DBH, plotA, 45.0)
        val height = reading(MeasureKind.HEIGHT, plotA, 45.001)
        val other = reading(MeasureKind.DBH, plotB, 43.0)
        val loose = reading(MeasureKind.DISTANCE, plotA, 44.0, number = null)
        val entries = listOf(height, other, dbh, loose)
        val edited = editQuickTreeReadings(entries, dbh, null, "edited note", changeSpecies = true, speciesCode = "GF")
        assertEquals(listOf(height.copy(speciesCode = "GF"), other, dbh.copy(speciesCode = "GF", note = "edited note"), loose), edited)
        val cleared = editQuickTreeReadings(edited, edited[2], null, "edited note", changeSpecies = true, speciesCode = null)
        assertNull(cleared[0].speciesCode)
        assertNull(cleared[2].speciesCode)
        assertEquals(other, cleared[1])
    }

    @Test fun noteOnlyEditDoesNotChangeSpeciesAndStaleEditorCannotReviveAReading() {
        val dbh = reading(MeasureKind.DBH, plotA, 45.0)
        val height = reading(MeasureKind.HEIGHT, plotA, 45.001).copy(speciesCode = "GF")
        val entries = listOf(height, dbh)
        val edited = editQuickTreeReadings(entries, dbh, null, "edited note", changeSpecies = false, speciesCode = "GF")
        assertEquals(listOf(height, dbh.copy(note = "edited note")), edited)
        assertThrows(IllegalStateException::class.java) {
            editQuickTreeReadings(edited, dbh, null, "stale", changeSpecies = true, speciesCode = null)
        }
        assertThrows(IllegalStateException::class.java) {
            editQuickTreeReadings(listOf(height), dbh, null, "stale", changeSpecies = true, speciesCode = null)
        }
    }

    @Test fun remeasureDraftUsesOnlyTheReadingBeingReplaced() {
        val dbh = reading(MeasureKind.DBH, plotA, 45.0).copy(note = "old DBH", damageCodes = listOf("trunk"))
        val height = reading(MeasureKind.HEIGHT, plotA, 45.001).copy(note = "old height", damageCodes = listOf("crown"))
        val other = reading(MeasureKind.DBH, plotB, 43.0).copy(note = "other plot", damageCodes = listOf("broken"))
        val lock = PendingTreeNumber.Lock(number = 7, plotID = plotA, replaceExisting = true)
        val all = listOf(other, height, dbh)
        val newDbh = PendingTreeNumber.withQuickRemeasureDraft(lock, MeasureKind.DBH, all)
        assertEquals("old DBH", newDbh.initialNote)
        assertEquals(listOf("trunk"), newDbh.initialDamageCodes)
        val newHeight = PendingTreeNumber.withQuickRemeasureDraft(lock, MeasureKind.HEIGHT, all)
        assertEquals("old height", newHeight.initialNote)
        assertEquals(listOf("crown"), newHeight.initialDamageCodes)
        val missing = PendingTreeNumber.withQuickRemeasureDraft(lock, MeasureKind.DBH, listOf(other, height))
        assertNull(missing.initialNote)
        assertTrue(missing.initialDamageCodes.isEmpty())
        assertNull(PendingTreeNumber.withQuickRemeasureDraft(lock.copy(replaceExisting = false), MeasureKind.DBH, all).initialNote)
    }
}
