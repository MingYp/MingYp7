// 职责：用系统 MediaExtractor + MediaCodec 把非 MP3 音频解码为 PCM，再交给内置 LAME 编码器产出真正 MP3 文件。
// 对外入口：MusicMp3Transcoder.transcode、MusicExportCancelledException。
// 取舍：解码器由 Android 系统提供（AAC/M4A、OGG、FLAC、WAV 等都能解），MP3 编码由 LAME 提供（192k 双声道 / 128k 单声道）；
//       PCM 按帧对齐分块流式转码，不把整首歌 PCM 全量留在内存里；封面保留为 ID3 标签。
package com.love.mingyp

import android.content.Context
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMetadataRetriever
import java.io.BufferedOutputStream
import java.io.File
import java.io.FileOutputStream

/** 用户主动取消导出或转码时抛出的专用异常，用来与解码失败区分、避免提示为错误。 */
class MusicExportCancelledException(message: String) : Exception(message)

/** 纯文件级转码执行器；必须在后台线程调用，所有原生资源在 finally 中释放。 */
internal object MusicMp3Transcoder {
    // MP3 标准支持的采样率集合，输入非标准采样率时选最接近的一档交给 LAME 内部重采样。
    private val supportedMp3Rates = intArrayOf(
        8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000,
    )

    /** 把最接近输入采样率的 MP3 合法采样率挑出来。 */
    private fun nearestMp3Rate(inputRate: Int): Int {
        var best = supportedMp3Rates[0]
        for (rate in supportedMp3Rates) {
            if (kotlin.math.abs(rate - inputRate) < kotlin.math.abs(best - inputRate)) best = rate
        }
        return best
    }

    /**
     * 解码 sourcePath 并把真正 MP3 写入 outputFile；isCancelled 返回 true 时尽快中止并清理半文件。
     */
    fun transcode(
        context: Context,
        sourcePath: String,
        outputFile: File,
        title: String?,
        artist: String?,
        album: String?,
        isCancelled: () -> Boolean = { false },
    ) {
        val source = File(sourcePath)
        require(source.isFile) { "源音频文件不存在或已被移动" }
        outputFile.parentFile?.mkdirs()
        // 若目标位置已有上次失败残留，先清掉重新生成。
        if (outputFile.exists() && !outputFile.delete()) {
            throw IllegalStateException("旧临时转码文件无法清理")
        }

        val extractor = MediaExtractor()
        var decoder: MediaCodec? = null
        var handle = 0L
        try {
            extractor.setDataSource(source.absolutePath)
            // 找到第一条音轨并读取格式参数。
            var trackIndex = -1
            var format: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val candidate = extractor.getTrackFormat(i)
                val mime = candidate.getString(MediaFormat.KEY_MIME) ?: ""
                if (mime.startsWith("audio/")) {
                    trackIndex = i
                    format = candidate
                    break
                }
            }
            require(trackIndex >= 0 && format != null) { "文件里没有可识别的音频音轨" }
            extractor.selectTrack(trackIndex)
            val mime = format.getString(MediaFormat.KEY_MIME) ?: ""
            val sampleRate = if (format.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else 44100
            val channels = if (format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                format.getInteger(MediaFormat.KEY_CHANNEL_COUNT)
            } else 2
            require(channels in 1..2) { "暂不支持 $channels 声道音轨转码（仅支持单/双声道）" }
            require(sampleRate in 8000..96000) { "不支持的音频采样率 $sampleRate Hz" }

            // 读取源文件内嵌封面（可选），供转码后的 ID3 标签一并保留；失败只忽略封面。
            val coverArt = try {
                val retriever = MediaMetadataRetriever()
                try {
                    retriever.setDataSource(source.absolutePath)
                    retriever.embeddedPicture
                } finally {
                    retriever.release()
                }
            } catch (_: Exception) {
                null
            }

            val outRate = nearestMp3Rate(sampleRate)
            val bitrate = if (channels == 1) 128 else 192
            handle = Mp3LameEncoder.nativeOpen(sampleRate, outRate, channels, bitrate, title, artist, album, coverArt)
            val frameBytes = channels * 2

            // 流式编码已对齐的 PCM 字节块；返回剩余的未对齐尾字节供下一块拼接。
            fun encodeAligned(
                pcmPart: ByteArray,
                leftover: ByteArray,
                out: BufferedOutputStream,
                isLast: Boolean,
            ): ByteArray {
                val combined = ByteArray(leftover.size + pcmPart.size)
                System.arraycopy(leftover, 0, combined, 0, leftover.size)
                System.arraycopy(pcmPart, 0, combined, leftover.size, pcmPart.size)
                val usable = if (isLast) {
                    combined.size - (combined.size % 2)
                } else {
                    combined.size - (combined.size % frameBytes)
                }
                if (usable > 0) {
                    val aligned = if (usable == combined.size) combined else combined.copyOf(usable)
                    val encoded = Mp3LameEncoder.nativeEncode(handle, aligned)
                    if (encoded.isNotEmpty()) out.write(encoded)
                }
                // 非最后一块保留不足一帧的尾巴下次拼；最后一块余下不足半采样的字节忽略。
                return if (usable < combined.size) combined.copyOfRange(usable, combined.size) else ByteArray(0)
            }

            val rawOutput = outputFile
            BufferedOutputStream(FileOutputStream(rawOutput)).use { out ->
                // WAV 等 PCM 原格式直接由提取器读出 16-bit 小端样本；压缩格式走 MediaCodec 解码。
                if (mime == "audio/raw") {
                    var leftover = ByteArray(0)
                    val directBuf = java.nio.ByteBuffer.allocateDirect(65536)
                    while (true) {
                        if (isCancelled()) throw MusicExportCancelledException("已取消")
                        directBuf.clear()
                        val size = extractor.readSampleData(directBuf, 0)
                        if (size <= 0) break
                        extractor.advance()
                        val part = ByteArray(size)
                        directBuf.position(0)
                        directBuf.get(part)
                        leftover = encodeAligned(part, leftover, out, isLast = false)
                    }
                    encodeAligned(ByteArray(0), leftover, out, isLast = true)
                } else {
                    val codec = MediaCodec.createDecoderByType(mime)
                    decoder = codec
                    codec.configure(format, null, null, 0)
                    codec.start()
                    val info = MediaCodec.BufferInfo()
                    var inputDone = false
                    var outputDone = false
                    var leftover = ByteArray(0)
                    // 同时推进输入与输出队列，直到遇到解码器 EOF 标志。
                    while (!outputDone) {
                        if (isCancelled()) throw MusicExportCancelledException("已取消")
                        if (!inputDone) {
                            val inIndex = codec.dequeueInputBuffer(10_000)
                            if (inIndex >= 0) {
                                val inBuffer = codec.getInputBuffer(inIndex)
                                if (inBuffer == null) {
                                    codec.queueInputBuffer(inIndex, 0, 0, 0, 0)
                                } else {
                                    inBuffer.clear()
                                    val size = extractor.readSampleData(inBuffer, 0)
                                    if (size < 0) {
                                        codec.queueInputBuffer(inIndex, 0, 0, 0, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                                        inputDone = true
                                    } else {
                                        val ptsUs = extractor.sampleTime
                                        extractor.advance()
                                        codec.queueInputBuffer(inIndex, 0, size, ptsUs, 0)
                                    }
                                }
                            }
                        }
                        val outIndex = codec.dequeueOutputBuffer(info, 10_000)
                        when {
                            outIndex >= 0 -> {
                                val outBuffer = codec.getOutputBuffer(outIndex)
                                if (outBuffer != null && info.size > 0) {
                                    val safeSize = info.size - (info.size % 2)
                                    if (safeSize > 0) {
                                        // 先把 limit 复位到容量再定位 offset，避免部分解码器返回的 limit 小于 offset 抛异常。
                                        outBuffer.clear()
                                        outBuffer.position(info.offset)
                                        outBuffer.limit(info.offset + safeSize)
                                        val part = ByteArray(safeSize)
                                        outBuffer.get(part)
                                        leftover = encodeAligned(part, leftover, out, isLast = false)
                                    }
                                }
                                codec.releaseOutputBuffer(outIndex, false)
                                if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                                    outputDone = true
                                }
                            }
                            // 缓冲重组或格式变化时继续主循环，下一次循环会重新喂输入或取输出。
                            outIndex == MediaCodec.INFO_TRY_AGAIN_LATER ||
                                outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED ||
                                outIndex == MediaCodec.INFO_OUTPUT_BUFFERS_CHANGED -> Unit
                        }
                    }
                    // 解码结束后补齐尾字节对齐部分送入编码器，再冲刷 LAME 帧缓存。
                    encodeAligned(ByteArray(0), leftover, out, isLast = true)
                }
                val tail = Mp3LameEncoder.nativeFinish(handle)
                // 标记句柄已关闭，避免外层 finally 二次释放。
                handle = 0
                if (tail.isNotEmpty()) out.write(tail)
                out.flush()
            }

            // 成品过小说明解码输出异常或文件内容不是有效音频。
            if (!outputFile.isFile || outputFile.length() < 4 * 1024) {
                throw IllegalStateException("转码后音频内容为空或过小")
            }
        } catch (error: Throwable) {
            // 失败或取消不留下看似可播放的半残 MP3。
            if (outputFile.exists()) outputFile.delete()
            throw error
        } finally {
            if (handle != 0L) {
                // 仅在未正常 finish 时调用 abort 兜底释放原生内存。
                try { Mp3LameEncoder.nativeAbort(handle) } catch (_: Exception) {}
            }
            try { decoder?.stop() } catch (_: Exception) {}
            try { decoder?.release() } catch (_: Exception) {}
            extractor.release()
        }
    }
}
