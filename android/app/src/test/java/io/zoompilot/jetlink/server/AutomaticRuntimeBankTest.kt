package io.zoompilot.jetlink.server

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class AutomaticRuntimeBankTest {
    @get:Rule val temporary = TemporaryFolder()

    @Test
    fun aGpuOnlyBankDoesNotNeedOrtOrQnn() {
        val bank = temporary.newFolder()
        File(bank, "libLiteRt.so").writeText("runtime")
        File(bank, "libLiteRtClGlAccelerator.so").writeText("gpu")
        val identity = automaticRuntimeBankIdentity(bank)
        assertNotNull(identity)
        assertEquals(64, identity!!.length)
        File(bank, "libQnnHtp.so").writeText("optional-npu")
        assertNotEquals(identity, automaticRuntimeBankIdentity(bank))
    }

    @Test
    fun changesToEachPackagedLiteRtLibraryInvalidateTheBank() {
        for ((index, name) in listOf(
            "libLiteRt.so", "libLiteRtClGlAccelerator.so",
            "libLiteRtDispatch_GoogleTensor.so", "libLiteRtCompilerPlugin_google_tensor.so",
        ).withIndex()) {
            val bank = temporary.newFolder("runtime-$index")
            File(bank, "libonnxruntime.so").writeText("ort")
            val library = File(bank, name).apply { writeText("before") }
            val before = automaticRuntimeBankIdentity(bank)
            library.writeText("after")
            assertNotEquals(name, before, automaticRuntimeBankIdentity(bank))
        }
    }

    @Test
    fun libraryOrderIsStableAndUnrelatedFilesDoNotChangeTheIdentity() {
        val first = temporary.newFolder()
        val second = temporary.newFolder()
        for (name in listOf("libQnnHtp.so", "libLiteRt.so", "libonnxruntime.so")) File(first, name).writeText(name)
        for (name in listOf("libonnxruntime.so", "libLiteRt.so", "libQnnHtp.so")) File(second, name).writeText(name)
        val before = automaticRuntimeBankIdentity(first)
        assertEquals(before, automaticRuntimeBankIdentity(second))
        File(first, "model.onnx").writeText("model")
        File(first, "libunrelated.so").writeText("other runtime")
        assertEquals(before, automaticRuntimeBankIdentity(first))
    }

    @Test
    fun missingOrEmptyBanksHaveNoIdentity() {
        val empty = temporary.newFolder()
        assertNull(automaticRuntimeBankIdentity(empty))
        assertNull(automaticRuntimeBankIdentity(File(empty, "missing")))
    }
}
