// SPDX-License-Identifier: GPL-3.0-or-later
package com.calebc42.jetpacs.companion

import java.nio.file.Files
import java.util.Base64
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ExternalFileSharingTest {
    @Test
    fun inlineMaterializationPreservesFilenameAndBytes() {
        val root = Files.createTempDirectory("jetpacs-ext-share").toFile()
        try {
            val payload = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
            val file = ExternalFileSharing.materializeTargetFile(
                root = root,
                rawName = "diagram.png",
                args = buildJsonObject {
                    put("name", "diagram.png")
                    put("mime", "image/png")
                    put("data_base64", Base64.getEncoder().encodeToString(payload))
                },
            )
            assertEquals("diagram.png", file.name)
            assertArrayEquals(payload, file.readBytes())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun chunkedStagingConcatenatesContiguousChunksAndRejectsOffsetGaps() {
        val root = Files.createTempDirectory("jetpacs-ext-stage").toFile()
        try {
            val partA = "hello-".toByteArray(Charsets.UTF_8)
            val partB = "world".toByteArray(Charsets.UTF_8)
            ExternalFileSharing.stageChunkInRoot(
                root,
                buildJsonObject {
                    put("id", "stage:one")
                    put("offset", 0L)
                    put("data_base64", Base64.getEncoder().encodeToString(partA))
                },
            )
            assertFalse(
                runCatching {
                    ExternalFileSharing.stageChunkInRoot(
                        root,
                        buildJsonObject {
                            put("id", "stage:one")
                            put("offset", 99L)
                            put("data_base64", Base64.getEncoder().encodeToString(partB))
                        },
                    )
                }.isSuccess,
            )
            ExternalFileSharing.stageChunkInRoot(
                root,
                buildJsonObject {
                    put("id", "stage:one")
                    put("offset", partA.size.toLong())
                    put("data_base64", Base64.getEncoder().encodeToString(partB))
                },
            )
            val target = ExternalFileSharing.materializeTargetFile(
                root = root,
                rawName = "report.pdf",
                args = buildJsonObject {
                    put("name", "report.pdf")
                    put("mime", "application/pdf")
                    put("staged_id", "stage:one")
                },
            )
            assertEquals("report.pdf", target.name)
            assertEquals("hello-world", target.readText(Charsets.UTF_8))
        } finally {
            root.deleteRecursively()
        }
    }

    @Test
    fun rejectsTraversalFilenamesAndPrunesOldSlots() {
        val root = Files.createTempDirectory("jetpacs-ext-prune").toFile()
        try {
            assertFalse(runCatching { ExternalFileSharing.sanitizeFileName("../secret") }.isSuccess)
            assertFalse(runCatching { ExternalFileSharing.sanitizeFileName("a/b.png") }.isSuccess)
            assertFalse(runCatching { ExternalFileSharing.sanitizeFileName("..") }.isSuccess)

            val oldSlot = ExternalFileSharing.materializeTargetFile(
                root = root,
                rawName = "old.png",
                args = buildJsonObject {
                    put("data_base64", Base64.getEncoder().encodeToString(ByteArray(32) { 1 }))
                },
                nowMs = 1_000L,
            )
            assertTrue(oldSlot.exists())
            ExternalFileSharing.pruneCacheLocked(root, nowMs = 1_000L + 25L * 3600L * 1000L)
            assertFalse(oldSlot.exists())
        } finally {
            root.deleteRecursively()
        }
    }
}
