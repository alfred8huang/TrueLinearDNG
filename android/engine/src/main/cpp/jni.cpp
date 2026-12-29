// SPDX-License-Identifier: MIT
#include "pipeline.hpp"
#include <jni.h>
#include <memory>
#include <string>

namespace {
std::string toStdString(JNIEnv* env, jstring s) {
    if (!s) return {};
    const char* utf = env->GetStringUTFChars(s, nullptr);
    if (!utf) return {};
    std::string out(utf);
    env->ReleaseStringUTFChars(s, utf);
    return out;
}

void throwJava(JNIEnv* env, const char* clsName, const std::string& msg) {
    if (env->ExceptionCheck()) return;
    jclass cls = env->FindClass(clsName);
    if (cls) env->ThrowNew(cls, msg.c_str());
}

tl::Backend toBackend(jint code) {
    switch (code) {
        case 1: return tl::Backend::Vulkan;
        case 2: return tl::Backend::Cpu;
        default: return tl::Backend::Auto;
    }
}

tl::Look loadLook(JNIEnv* env, jstring cubePath, jboolean encodedSrgb) {
    std::string path = toStdString(env, cubePath);
    if (path.empty()) return tl::Look();
    return tl::Look(path, encodedSrgb == JNI_TRUE);
}
} // namespace

extern "C" {

JNIEXPORT jboolean JNICALL
Java_io_truelinear_dng_TrueLinearDNG_isVulkanAvailableNative(JNIEnv*, jclass) {
    return tl::vulkanAvailable() ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jstring JNICALL
Java_io_truelinear_dng_TrueLinearDNG_vulkanDeviceNameNative(JNIEnv* env, jclass) {
    std::string name = tl::vulkanDeviceName();
    return env->NewStringUTF(name.c_str());
}

JNIEXPORT jlong JNICALL
Java_io_truelinear_dng_TrueLinearDNG_openNative(JNIEnv* env, jclass, jstring jPath) {
    try {
        auto src = std::make_unique<tl::Source>(tl::decode(toStdString(env, jPath)));
        return reinterpret_cast<jlong>(src.release());
    } catch (const std::exception& e) {
        throwJava(env, "java/lang/RuntimeException", e.what());
        return 0;
    }
}

JNIEXPORT void JNICALL
Java_io_truelinear_dng_TrueLinearDNG_closeNative(JNIEnv*, jclass, jlong handle) {
    delete reinterpret_cast<tl::Source*>(handle);
}

JNIEXPORT jintArray JNICALL
Java_io_truelinear_dng_TrueLinearDNG_sourceInfoNative(JNIEnv* env, jclass, jlong handle) {
    auto* src = reinterpret_cast<tl::Source*>(handle);
    if (!src) {
        throwJava(env, "java/lang/IllegalStateException", "DngSource already closed");
        return nullptr;
    }
    jint vals[3] = {src->image.size.w, src->image.size.h, src->orientation};
    jintArray arr = env->NewIntArray(3);
    if (arr) env->SetIntArrayRegion(arr, 0, 3, vals);
    return arr;
}

JNIEXPORT jintArray JNICALL
Java_io_truelinear_dng_TrueLinearDNG_renderPreviewNative(
    JNIEnv* env, jclass, jlong handle,
    jstring cubePath, jboolean encodedSrgb,
    jint mp, jfloat diffusion, jfloat glow, jfloat halation,
    jboolean mild, jint backendCode, jint longest, jintArray outSize
) {
    try {
        auto* src = reinterpret_cast<tl::Source*>(handle);
        if (!src) throw std::runtime_error("DngSource already closed");
        tl::Look look = loadLook(env, cubePath, encodedSrgb);
        tl::Settings settings;
        settings.mp = mp;
        settings.diffusion = diffusion;
        settings.glow = glow;
        settings.halation = halation;
        settings.mild = (mild == JNI_TRUE);
        settings.backend = toBackend(backendCode);
        tl::Preview p = tl::preview(*src, look, settings, longest);
        if (outSize && env->GetArrayLength(outSize) >= 2) {
            jint dims[2] = {p.size.w, p.size.h};
            env->SetIntArrayRegion(outSize, 0, 2, dims);
        }
        jintArray pixels = env->NewIntArray(jsize(p.argb.size()));
        if (!pixels) return nullptr;
        env->SetIntArrayRegion(pixels, 0, jsize(p.argb.size()),
                               reinterpret_cast<const jint*>(p.argb.data()));
        return pixels;
    } catch (const std::exception& e) {
        throwJava(env, "java/lang/RuntimeException", e.what());
        return nullptr;
    }
}

JNIEXPORT jint JNICALL
Java_io_truelinear_dng_TrueLinearDNG_renderCanvas24Native(
    JNIEnv* env, jclass, jlong handle,
    jstring cubePath, jboolean encodedSrgb, jint stageCode,
    jfloat diffusion, jfloat glow, jfloat halation,
    jboolean mild, jint backendCode, jobject directOutBuffer, jintArray outSize
) {
    try {
        auto* src = reinterpret_cast<tl::Source*>(handle);
        if (!src) throw std::runtime_error("DngSource already closed");
        void* dst = env->GetDirectBufferAddress(directOutBuffer);
        jlong cap = env->GetDirectBufferCapacity(directOutBuffer);
        if (!dst || cap <= 0) throw std::invalid_argument("Expected a direct ByteBuffer");

        tl::Look look = loadLook(env, cubePath, encodedSrgb);
        tl::Settings settings;
        settings.mp = 24;
        settings.diffusion = diffusion;
        settings.glow = glow;
        settings.halation = halation;
        settings.mild = (mild == JNI_TRUE);
        settings.backend = toBackend(backendCode);

        tl::Pipeline pipe(*src, look, settings);
        const tl::Size s = pipe.sensorSize();
        const size_t required = s.n() * sizeof(tl::Half4);
        if (static_cast<size_t>(cap) < required) {
            throw std::invalid_argument("Direct ByteBuffer too small for 24MP RGBA16F canvas");
        }
        pipe.canvas24(static_cast<tl::Half4*>(dst),
                      stageCode == 0 ? tl::Stage::Scene : tl::Stage::Graded);
        if (outSize && env->GetArrayLength(outSize) >= 2) {
            jint dims[2] = {s.w, s.h};
            env->SetIntArrayRegion(outSize, 0, 2, dims);
        }
        return pipe.activeBackend() == tl::Backend::Vulkan ? 1 : 2;
    } catch (const std::exception& e) {
        throwJava(env, "java/lang/RuntimeException", e.what());
        return 0;
    }
}

} // extern "C"
