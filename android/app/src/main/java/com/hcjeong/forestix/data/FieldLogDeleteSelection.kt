package com.hcjeong.forestix.data

/** An on-screen confirmation is valid only for the exact live rows it showed. */
class FieldLogDeleteConflict : IllegalStateException("The selected records changed. Review your selection and try again.")

internal suspend fun <Row, Key : Any> verifyFieldLogDeleteSelection(
    expected: List<Row>,
    identity: (Row) -> Key,
    current: suspend (Key) -> Row?,
) {
    if (expected.isEmpty() || expected.map(identity).toSet().size != expected.size) {
        throw FieldLogDeleteConflict()
    }
    // Validate the whole selection inside the same transaction that deletes
    // it, before making even the first change.
    for (row in expected) {
        if (current(identity(row)) != row) throw FieldLogDeleteConflict()
    }
}
