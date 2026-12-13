package com.hcjeong.forestix.data

import java.util.UUID

/** Tree numbers restart in each plot. Standalone readings are identified by UUID. */
internal data class QuickTreeAddress(val plotID: UUID?, val number: Int) {
    fun contains(reading: QuickMeasureEntry): Boolean = reading.plotID == plotID && reading.treeNumber == number
}

internal fun QuickMeasureEntry.treeAddress(): QuickTreeAddress? = treeNumber?.let { QuickTreeAddress(plotID, it) }

/** Pick the near-tree DBH fix on both Map and Details. Incoming rows are newest first. */
internal fun preferredQuickTreeFix(entries: List<QuickMeasureEntry>): QuickMeasureEntry? {
    val located = entries.filter { it.latitude != null && it.longitude != null }
    return located.firstOrNull { it.kind == MeasureKind.DBH }
        ?: located.firstOrNull { it.kind == MeasureKind.HEIGHT } ?: located.firstOrNull()
}

/** Only explicitly corrected species is tree-wide. Other changes belong to one reading. */
internal fun editQuickTreeReadings(
    current: List<QuickMeasureEntry>, original: QuickMeasureEntry, typedValue: Double?, note: String?,
    changeSpecies: Boolean, speciesCode: String?,
): List<QuickMeasureEntry> {
    check(current.singleOrNull { it.id == original.id } == original) { "This reading changed. Close and reopen it before editing." }
    val address = original.treeAddress()
    return current.map { reading ->
        val isPrimary = reading.id == original.id
        val editsSpecies = changeSpecies && (isPrimary || address?.contains(reading) == true)
        if (!isPrimary && !editsSpecies) reading else {
            val edited = if (isPrimary && typedValue != null) reading.typedValue(typedValue) else reading
            edited.copy(speciesCode = if (editsSpecies) speciesCode else edited.speciesCode,
                note = if (isPrimary) note else edited.note)
        }
    }
}
