package com.hcjeong.forestix.ui.screens

import com.hcjeong.forestix.data.EntryRow
import com.hcjeong.forestix.data.FieldLogDeleteConflict
import com.hcjeong.forestix.data.MeasureKind
import com.hcjeong.forestix.data.QuickMeasureDao
import com.hcjeong.forestix.data.QuickMeasureEntry
import com.hcjeong.forestix.data.verifyFieldLogDeleteSelection
import com.hcjeong.forestix.data.cruise.Tree
import com.hcjeong.forestix.data.cruise.TreeStatus
import com.hcjeong.forestix.data.fieldstudy.DistanceValidationLog
import com.hcjeong.forestix.sensors.ConfidenceTier
import com.hcjeong.forestix.sensors.DBHMethod
import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Proxy
import java.util.UUID
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class FieldLogDeleteSelectionTest {
    private fun quick(kind: MeasureKind, plot: UUID, number: Int = 1) =
        QuickMeasureEntry.typed(kind, 25.0, number, plotID = plot)

    private fun cruise(plot: UUID) = Tree(id = UUID.randomUUID(), plotId = plot, treeNumber = 1,
        speciesCode = "DF", status = TreeStatus.LIVE, dbhCm = 30f, dbhMethod = DBHMethod.MANUAL_CALIPER,
        dbhSigmaMm = null, dbhRmseMm = null, dbhCoverageDeg = null, dbhNInliers = null,
        dbhConfidence = ConfidenceTier.GREEN, dbhIsIrregular = false,
        heightM = null, heightMethod = null, heightSource = null, heightSigmaM = null,
        heightDHM = null, heightAlphaTopDeg = null, heightAlphaBaseDeg = null, heightConfidence = null,
        bearingFromCenterDeg = null, distanceFromCenterM = null, boundaryCall = null,
        crownClass = null, damageCodes = emptyList(), isMultistem = false, parentTreeId = null,
        notes = "fixture", photoPath = "example.jpg", rawScanPath = "example.ply", createdAt = 100,
        updatedAt = 101, deletedAt = null)

    @Test fun groupedQuickSelectionKeepsUnselectedPlotWithSameTreeNumber() {
        val plot = UUID.randomUUID()
        val dbh = quick(MeasureKind.DBH, plot)
        val height = quick(MeasureKind.HEIGHT, plot)
        val other = quick(MeasureKind.DBH, UUID.randomUUID())
        val section = FieldLogSection("fixture", projectLabel = null, plotLabel = "Plot", measuredAt = 1,
            quickRows = fieldLogRows(listOf(dbh, height, other)))
        val id = fieldLogTreeRowId(plot, 1)
        val plan = fieldLogDeletePlan(FieldLogSelection.Quick(setOf(id)), listOf(section)) as FieldLogDeletePlan.Quick
        assertEquals(1, plan.rowCount)
        assertEquals(setOf(dbh, height), plan.readings.toSet())
        assertNull(fieldLogDeletePlan(FieldLogSelection.Quick(setOf(id, "not-visible")), listOf(section)))
    }

    @Test fun validationSelectionDoesNotTakeQuickRowsOrInvisibleValidationRuns() {
        val run = DistanceValidationLog.Tree(UUID.randomUUID().toString(), "same name", emptyMap(),
            null, null, null, null, null, null, null, null)
        val other = run.copy(id = UUID.randomUUID().toString())
        val picked = FieldLogSelection.Validation(setOf(run.id))
        assertEquals(listOf(run), (fieldLogDeletePlan(picked, emptyList(), listOf(run, other)) as FieldLogDeletePlan.Validation).sessions)
        assertNull(fieldLogDeletePlan(picked, emptyList(), listOf(other)))
    }

    @Test fun quickDaoDeletesConfirmedIdsOnlyAndRefusesStaleSelectionBeforeWriting() = runBlocking<Unit> {
        val plot = UUID.randomUUID()
        val dbh = quick(MeasureKind.DBH, plot)
        val height = quick(MeasureKind.HEIGHT, plot)
        val other = quick(MeasureKind.DBH, UUID.randomUUID())
        val rows = listOf(dbh, height, other).map(EntryRow::from).associateBy { it.id }.toMutableMap()
        var deleteCalls = 0
        val dao = dao<QuickMeasureDao> { proxy, name, args -> when (name) {
            "allEntries" -> rows.values.toList()
            "deleteFieldLogReadings" -> defaultMethod<QuickMeasureDao>(proxy, name, args)
            "deleteFieldLogReadingsById" -> {
                deleteCalls++
                (args[0] as List<*>).count { rows.remove(it as String) != null }
            }
            else -> error(name)
        } }
        assertTrue(runCatching { dao.deleteFieldLogReadings(listOf(dbh, height.copy(note = "stale"))) }.exceptionOrNull() is FieldLogDeleteConflict)
        assertEquals(0, deleteCalls)
        assertEquals(listOf(other), dao.deleteFieldLogReadings(listOf(dbh, height)))
        assertEquals(setOf(other.id.toString()), rows.keys)
    }

    @Test fun cruiseSelectionKeepsExactPlotAndLiveSnapshot() = runBlocking<Unit> {
        val first = cruise(UUID.randomUUID())
        val second = cruise(UUID.randomUUID())
        val unrelated = cruise(UUID.randomUUID())
        val rows = listOf(first, second, unrelated).associateBy { it.id }
        val sections = rows.values.map {
            FieldLogSection(it.plotId.toString(), it.plotId, "Cruise", "Plot", cruiseRows = listOf(FieldLogCruiseRow.from(it)), measuredAt = 1)
        }
        val picked = FieldLogSelection.Cruise(setOf(first.id, second.id))
        val plan = fieldLogDeletePlan(picked, sections) as FieldLogDeletePlan.Cruise
        assertEquals(setOf(first.id, second.id), plan.trees.map { it.id }.toSet())
        verifyFieldLogDeleteSelection(plan.trees, Tree::id) { rows[it] }
        val moved = second.copy(plotId = UUID.randomUUID())
        assertTrue(runCatching {
            verifyFieldLogDeleteSelection(plan.trees, Tree::id) { if (it == second.id) moved else rows[it] }
        }.exceptionOrNull() is FieldLogDeleteConflict)
    }

    private inline fun <reified D> dao(noinline perform: (Any, String, Array<out Any?>) -> Any?): D =
        Proxy.newProxyInstance(D::class.java.classLoader, arrayOf(D::class.java)) { proxy, method, args ->
            perform(proxy, method.name, args ?: emptyArray())
        } as D

    // Exercise the production transaction BODY behind a fake DAO on the JVM.
    private inline fun <reified D> defaultMethod(proxy: Any, name: String, args: Array<out Any?>): Any? = try {
        Class.forName("${D::class.java.name}\$DefaultImpls").methods.single { it.name == name }.invoke(null, proxy, *args)
    } catch (e: InvocationTargetException) { throw e.targetException }
}
