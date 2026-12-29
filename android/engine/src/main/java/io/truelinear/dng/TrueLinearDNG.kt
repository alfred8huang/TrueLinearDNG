// SPDX-License-Identifier: MIT
package io.truelinear.dng

import android.graphics.Bitmap
import java.io.Closeable
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicLong

/**
 * TrueLinearDNG Android entry point (Vulkan 1.1 Compute with transparent CPU fallback).
 *
 * - Zero Gradle shader-compiler plugins required: SPIR-V compute kernels are embedded.
 * - Zero static libvulkan.so link dependency: loaded dynamically via dlopen("libvulkan.so").
 * - Drop-in [Backend.AUTO] selects Vulkan 1.1+ when available and falls back to multi-threaded CPU otherwise.
 */
object TrueLinearDNG {
    init {
        System.loadLibrary("truelinear")
    }

    enum class Backend(internal val nativeCode: Int) {
        AUTO(0),
        VULKAN(1),
        CPU(2),
    }

    enum class Stage(internal val nativeCode: Int) {
        SCENE_LINEAR(0),
        GRADED_LINEAR(1),
    }

    data class Optics(
        val diffusion: Float = 0.12f,
        val glow: Float = 0.25f,
        val halation: Float = 0.10f,
    ) {
        companion object {
            val OFF = Optics(0f, 0f, 0f)
            val MEDIUM = Optics(0.12f, 0.25f, 0.10f)
        }
    }

    data class RenderOptions(
        val cubePath: String? = null,
        val encodedSrgbLut: Boolean = true,
        val optics: Optics = Optics.MEDIUM,
        val mild: Boolean = false,
        val backend: Backend = Backend.AUTO,
    )

    data class Canvas24Result(
        val width: Int,
        val height: Int,
        val rgba16f: ByteBuffer,
        val usedBackend: Backend,
    )

    val isVulkanAvailable: Boolean
        get() = isVulkanAvailableNative()

    val vulkanDeviceName: String
        get() = vulkanDeviceNameNative()

    fun open(dngPath: String): DngSource {
        val handle = openNative(dngPath)
        require(handle != 0L) { "Failed to decode DNG: $dngPath" }
        return DngSource(handle)
    }

    class DngSource internal constructor(handle: Long) : Closeable {
        private val nativeHandle = AtomicLong(handle)

        val info: Triple<Int, Int, Int>
            get() {
                val arr = sourceInfoNative(requireHandle())
                return Triple(arr[0], arr[1], arr[2])
            }

        /** Renders a bounded interactive preview Bitmap (longest edge 64..2048). */
        fun renderPreview(
            options: RenderOptions = RenderOptions(),
            longestEdge: Int = 1800,
            mp: Int = 24,
        ): Bitmap {
            val dims = IntArray(2)
            val argb = renderPreviewNative(
                requireHandle(),
                options.cubePath,
                options.encodedSrgbLut,
                mp,
                options.optics.diffusion,
                options.optics.glow,
                options.optics.halation,
                options.mild,
                options.backend.nativeCode,
                longestEdge,
                dims,
            )
            return Bitmap.createBitmap(argb, dims[0], dims[1], Bitmap.Config.ARGB_8888)
        }

        /**
         * Renders one 24MP RGBA16Float Display P3 canvas into a direct [ByteBuffer].
         * Release previous canvas buffers immediately when switching photos.
         */
        fun renderCanvas24(
            stage: Stage = Stage.GRADED_LINEAR,
            options: RenderOptions = RenderOptions(),
        ): Canvas24Result {
            val (srcW, srcH, _) = info
            val outW = 2 * kotlin.math.round(srcW * 0.707f).toInt()
            val outH = 2 * kotlin.math.round(srcH * 0.707f).toInt()
            val buf = ByteBuffer.allocateDirect(outW * outH * 8).order(ByteOrder.LITTLE_ENDIAN)
            val dims = IntArray(2)
            val usedCode = renderCanvas24Native(
                requireHandle(),
                options.cubePath,
                options.encodedSrgbLut,
                stage.nativeCode,
                options.optics.diffusion,
                options.optics.glow,
                options.optics.halation,
                options.mild,
                options.backend.nativeCode,
                buf,
                dims,
            )
            val used = if (usedCode == 1) Backend.VULKAN else Backend.CPU
            return Canvas24Result(dims[0], dims[1], buf, used)
        }

        private fun requireHandle(): Long {
            val h = nativeHandle.get()
            check(h != 0L) { "DngSource already closed" }
            return h
        }

        override fun close() {
            val h = nativeHandle.getAndSet(0L)
            if (h != 0L) closeNative(h)
        }
    }

    @JvmStatic private external fun isVulkanAvailableNative(): Boolean
    @JvmStatic private external fun vulkanDeviceNameNative(): String
    @JvmStatic private external fun openNative(path: String): Long
    @JvmStatic private external fun closeNative(handle: Long)
    @JvmStatic private external fun sourceInfoNative(handle: Long): IntArray
    @JvmStatic private external fun renderPreviewNative(
        handle: Long,
        cubePath: String?,
        encodedSrgb: Boolean,
        mp: Int,
        diffusion: Float,
        glow: Float,
        halation: Float,
        mild: Boolean,
        backend: Int,
        longest: Int,
        outSize: IntArray,
    ): IntArray

    @JvmStatic private external fun renderCanvas24Native(
        handle: Long,
        cubePath: String?,
        encodedSrgb: Boolean,
        stage: Int,
        diffusion: Float,
        glow: Float,
        halation: Float,
        mild: Boolean,
        backend: Int,
        directOutBuffer: ByteBuffer,
        outSize: IntArray,
    ): Int
}
