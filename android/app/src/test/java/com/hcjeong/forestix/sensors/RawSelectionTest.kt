package com.hcjeong.forestix.sensors

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

class RawSelectionTest {
    @get:Rule val temp = TemporaryFolder()

    @Test fun exactBundleAndCompanionTraceOnly() {
        val root = temp.newFolder("raw")
        val wanted = setOf("a/manifest.json", "a/photo/top.jpg", "height-tracking-a.json")
        val all = wanted + setOf("ab/manifest.json", "height-tracking-ab.json", "broken/depth.bin")
        for (path in all) File(root, path).apply { parentFile!!.mkdirs(); writeText("synthetic") }
        fun files(ids: Set<String>?) = RawCaptureStore.rawExportFiles(root, ids).map { it.relativeTo(root).path }.toSet()
        assertEquals(wanted, files(setOf("a")))
        assertEquals(all, files(null))
        for (ids in listOf(emptySet(), setOf("a", "missing"), setOf("broken"), setOf("../"))) {
            assertTrue(runCatching { files(ids) }.isFailure)
        }
        Files.createSymbolicLink(File(root, "a/link").toPath(), temp.newFile().toPath())
        assertTrue(runCatching { files(setOf("a")) }.isFailure)
    }
}
