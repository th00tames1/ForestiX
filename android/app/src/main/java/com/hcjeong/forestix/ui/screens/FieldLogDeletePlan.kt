package com.hcjeong.forestix.ui.screens

import com.hcjeong.forestix.data.QuickMeasureEntry
import com.hcjeong.forestix.data.cruise.Tree
import com.hcjeong.forestix.data.fieldstudy.DistanceValidationLog

/** Exact rows confirmed by the user, never all records sharing a tree number. */
internal sealed interface FieldLogDeletePlan {
    val rowCount: Int

    data class Quick(override val rowCount: Int, val readings: List<QuickMeasureEntry>) : FieldLogDeletePlan
    data class Cruise(val trees: List<Tree>) : FieldLogDeletePlan {
        override val rowCount: Int get() = trees.size
    }
    data class Validation(val sessions: List<DistanceValidationLog.Tree>) : FieldLogDeletePlan {
        override val rowCount: Int get() = sessions.size
    }

    val confirmationTitle: String
        get() = if (rowCount == 1) "Delete 1 selected row?" else "Delete $rowCount selected rows?"

    val confirmationMessage: String
        get() = when (this) {
            is Quick -> "This permanently removes ${if (readings.size == 1) "1 reading" else "${readings.size} readings"} from Quick Measure. Photos and raw captures are kept."
            is Cruise -> "This removes the selected trees from the cruise log and plot totals. Projects, plots, photos, and raw captures are kept."
            is Validation -> "The selected runs will be removed from the log and validation CSV. Original photos and raw data are kept."
        }
}

internal fun fieldLogDeletePlan(
    selection: FieldLogSelection,
    visibleSections: List<FieldLogSection>,
    visibleValidation: List<DistanceValidationLog.Tree> = emptyList(),
): FieldLogDeletePlan? = when (selection) {
    is FieldLogSelection.Quick -> {
        val rows = visibleSections.flatMap { it.quickRows }.filter { it.id in selection.ids }
        val readings = rows.flatMap { it.entries }
        if (rows.isEmpty() || rows.size != selection.ids.size || rows.map { it.id }.toSet() != selection.ids ||
            rows.any { it.entries.isEmpty() } || readings.map { it.id }.toSet().size != readings.size
        ) null else FieldLogDeletePlan.Quick(rows.size, readings)
    }
    is FieldLogSelection.Cruise -> {
        val rows = visibleSections.flatMap { it.cruiseRows }.filter { it.id in selection.ids }
        val trees = rows.mapNotNull { row -> row.deletionSnapshot?.takeIf { it.id == row.id && it.plotId == row.plotID } }
        if (rows.isEmpty() || rows.size != selection.ids.size || rows.map { it.id }.toSet() != selection.ids ||
            trees.size != rows.size
        ) null else FieldLogDeletePlan.Cruise(trees)
    }
    is FieldLogSelection.Validation -> {
        val sessions = visibleValidation.filter { it.id in selection.ids }
        if (sessions.isEmpty() || sessions.size != selection.ids.size || sessions.map { it.id }.toSet() != selection.ids) null
        else FieldLogDeletePlan.Validation(sessions)
    }
}
