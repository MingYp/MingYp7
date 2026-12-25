// 职责：Kotlin 与 LAME C API 之间的 JNI 薄桥：打开编码上下文、送入交错 PCM 字节块、收尾冲刷 MP3 字节。
// 注意：句柄生命周期完全由 Kotlin 侧串行管理；取消或异常走 nativeAbort 释放，不重复 close。
#include <jni.h>
#include <algorithm>
#include <new>
#include <string>
#include <vector>
#include "lame.h"

namespace {

// 单次编码会话上下文：记录 LAME 句柄与声道数（计算每声道样本数需要）。
struct EncoderContext {
    lame_t lame;
    int channels;
};

// 把 Java 字符串转成 UTF-8 C 字符串写入 ID3 标签；空串或 null 时跳过。
void applyId3Text(lame_t gfp, jstring value, void (*setter)(lame_t, const char*), JNIEnv* env) {
    // 空 Java 字符串引用不需要调用 C setter。
    if (value == nullptr) return;
    const char* utf = env->GetStringUTFChars(value, nullptr);
    if (utf != nullptr) {
        // 内容非空才写入标签，避免生成空标签帧。
        if (utf[0] != '\0') setter(gfp, utf);
        env->ReleaseStringUTFChars(value, utf);
    }
}

// 向 Java 抛 IllegalArgumentException 或 RuntimeException 的统一小工具。
void throwJava(JNIEnv* env, const char* className, const std::string& message) {
    jclass cls = env->FindClass(className);
    if (cls != nullptr) env->ThrowNew(cls, message.c_str());
}

}  // namespace

extern "C" {

// 打开 LAME 编码器，配置 CBR 比特率、采样率与中文 ID3 标签（标题/歌手/专辑/封面），返回不透明句柄。
JNIEXPORT jlong JNICALL
Java_com_love_mingyp_Mp3LameEncoder_nativeOpen(
    JNIEnv* env, jobject /*thiz*/, jint inRate, jint outRate, jint channels, jint bitrateKbps,
    jstring title, jstring artist, jstring album, jbyteArray coverArt
) {
    if (channels != 1 && channels != 2) {
        throwJava(env, "java/lang/IllegalArgumentException", "MP3 转码仅支持单声道或双声道");
        return 0;
    }
    lame_t gfp = lame_init();
    if (gfp == nullptr) {
        throwJava(env, "java/lang/IllegalStateException", "LAME 初始化内存不足");
        return 0;
    }
    // 通道与采样率先设，再指定固定码率 MP3（兼容各播放器和车载设备）。
    lame_set_num_channels(gfp, channels);
    lame_set_in_samplerate(gfp, inRate);
    lame_set_out_samplerate(gfp, outRate);
    lame_set_brate(gfp, bitrateKbps);
    lame_set_VBR(gfp, vbr_off);
    lame_set_quality(gfp, 2);
    lame_set_mode(gfp, channels == 1 ? MONO : JOINT_STEREO);

    // 在 init_params 前启用 ID3v2 标签，LAME 会在首次输出时写入头部。
    id3tag_init(gfp);
    applyId3Text(gfp, title, id3tag_set_title, env);
    applyId3Text(gfp, artist, id3tag_set_artist, env);
    applyId3Text(gfp, album, id3tag_set_album, env);

    // 封面只嵌入 LAME 能识别的 JPEG/PNG，大小控制在 5MB 内；失败不影响音频编码。
    if (coverArt != nullptr) {
        const jsize size = env->GetArrayLength(coverArt);
        if (size >= 16 && size <= 5 * 1024 * 1024) {
            jbyte* data = env->GetByteArrayElements(coverArt, nullptr);
            if (data != nullptr) {
                const unsigned char* bytes = reinterpret_cast<unsigned char*>(data);
                const bool isJpeg = bytes[0] == 0xFF && bytes[1] == 0xD8;
                const bool isPng = bytes[0] == 0x89 && bytes[1] == 'P' && bytes[2] == 'N' && bytes[3] == 'G';
                if (isJpeg || isPng) {
                    id3tag_set_albumart(gfp, reinterpret_cast<const char*>(data), static_cast<size_t>(size));
                }
                env->ReleaseByteArrayElements(coverArt, data, JNI_ABORT);
            }
        }
    }

    const int initResult = lame_init_params(gfp);
    if (initResult < 0) {
        lame_close(gfp);
        throwJava(env, "java/lang/IllegalArgumentException",
                  "LAME 参数初始化失败（错误码 " + std::to_string(initResult) + "）");
        return 0;
    }
    EncoderContext* ctx = new (std::nothrow) EncoderContext{gfp, channels};
    if (ctx == nullptr) {
        lame_close(gfp);
        throwJava(env, "java/lang/OutOfMemoryError", "编码上下文分配失败");
        return 0;
    }
    return reinterpret_cast<jlong>(ctx);
}

// 编码一块小端交错 16-bit PCM 字节，返回本次产出的 MP3 帧字节（没有满帧输出时返回空数组）。
JNIEXPORT jbyteArray JNICALL
Java_com_love_mingyp_Mp3LameEncoder_nativeEncode(
    JNIEnv* env, jobject /*thiz*/, jlong handle, jbyteArray pcmBytes
) {
    EncoderContext* ctx = reinterpret_cast<EncoderContext*>(handle);
    if (ctx == nullptr || ctx->lame == nullptr || pcmBytes == nullptr) return env->NewByteArray(0);
    const jsize byteCount = env->GetArrayLength(pcmBytes);
    const int samplesPerChannel = byteCount / 2 / ctx->channels;
    if (samplesPerChannel <= 0) return env->NewByteArray(0);

    // LAME 官方建议缓冲区至少 1.25*每声道样本数 + 7200 字节，额外多留余量避免极端码率回包。
    std::vector<unsigned char> mp3(static_cast<size_t>(samplesPerChannel) * 5 / 4 + 16384);
    jbyte* pcm = env->GetByteArrayElements(pcmBytes, nullptr);
    if (pcm == nullptr) {
        throwJava(env, "java/lang/OutOfMemoryError", "PCM 缓冲区映射失败");
        return env->NewByteArray(0);
    }
    // Android 原生 ARM/ARM64 为小端，可直接把字节指针按 short* 交给 LAME。
    const int written = lame_encode_buffer_interleaved(
        ctx->lame,
        reinterpret_cast<short*>(pcm),
        samplesPerChannel,
        mp3.data(),
        static_cast<int>(mp3.size())
    );
    env->ReleaseByteArrayElements(pcmBytes, pcm, JNI_ABORT);
    if (written < 0) {
        throwJava(env, "java/lang/RuntimeException", "MP3 编码失败（错误码 " + std::to_string(written) + "）");
        return env->NewByteArray(0);
    }
    if (written == 0) return env->NewByteArray(0);
    jbyteArray out = env->NewByteArray(written);
    if (out != nullptr) {
        env->SetByteArrayRegion(out, 0, written, reinterpret_cast<const jbyte*>(mp3.data()));
    }
    return out;
}

// 冲刷编码器剩余 MP3 帧并释放编码上下文，返回最后一段 MP3 字节。
JNIEXPORT jbyteArray JNICALL
Java_com_love_mingyp_Mp3LameEncoder_nativeFinish(
    JNIEnv* env, jobject /*thiz*/, jlong handle
) {
    EncoderContext* ctx = reinterpret_cast<EncoderContext*>(handle);
    if (ctx == nullptr) return env->NewByteArray(0);
    std::vector<unsigned char> mp3(65536);
    const int written = lame_encode_flush(ctx->lame, mp3.data(), static_cast<int>(mp3.size()));
    lame_close(ctx->lame);
    ctx->lame = nullptr;
    delete ctx;
    if (written <= 0) return env->NewByteArray(0);
    jbyteArray out = env->NewByteArray(written);
    if (out != nullptr) {
        env->SetByteArrayRegion(out, 0, written, reinterpret_cast<const jbyte*>(mp3.data()));
    }
    return out;
}

// 异常或取消时直接关闭并释放编码上下文，不追求尾帧完整；句柄为 0 时安全忽略。
JNIEXPORT void JNICALL
Java_com_love_mingyp_Mp3LameEncoder_nativeAbort(
    JNIEnv* /*env*/, jobject /*thiz*/, jlong handle
) {
    EncoderContext* ctx = reinterpret_cast<EncoderContext*>(handle);
    if (ctx == nullptr) return;
    if (ctx->lame != nullptr) {
        lame_close(ctx->lame);
        ctx->lame = nullptr;
    }
    delete ctx;
}

}  // extern "C"
