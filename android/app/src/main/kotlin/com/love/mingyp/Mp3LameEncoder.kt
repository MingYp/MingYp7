// 职责：声明与 libmingyp_mp3.so 绑定的 JNI 外部方法签名。
// 取舍：只声明接口不管理缓冲队列，生命周期与 PCM 喂给节奏由 MusicMp3Transcoder 统一控制。
package com.love.mingyp

/** LAME 原生编码桥；每次只由单个后台线程串行持有句柄使用。 */
internal object Mp3LameEncoder {
    init {
        // 静态加载随本模块 CMake 编译出的共享库，加载失败由调用处捕获报告。
        System.loadLibrary("mingyp_mp3")
    }

    /** 打开 LAME 编码会话并写入标题、歌手、专辑与可选封面，返回非零句柄。 */
    external fun nativeOpen(
        inRate: Int,
        outRate: Int,
        channels: Int,
        bitrateKbps: Int,
        title: String?,
        artist: String?,
        album: String?,
        coverArt: ByteArray?,
    ): Long

    /** 送入小端交错 16-bit PCM 字节（长度需为声道字节宽的整数倍），返回本次编码出的 MP3 字节。 */
    external fun nativeEncode(handle: Long, pcmBytes: ByteArray): ByteArray

    /** 冲刷剩余编码帧并关闭句柄，返回尾部 MP3 字节；调用后句柄不可再用。 */
    external fun nativeFinish(handle: Long): ByteArray

    /** 中途异常或取消时强制释放句柄，不冲刷尾帧。 */
    external fun nativeAbort(handle: Long)
}
