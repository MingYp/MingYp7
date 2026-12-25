# 职责：把随仓库内置的 LAME 编码器源码编为静态库，再链接自研 JNI 桥输出 mingyp_mp3.so。
# 取舍：只编 19 个编码器 C 文件，不编 MP3 解码 mpglib、x86 汇编或测试程序；隐藏非 JNI 符号。
cmake_minimum_required(VERSION 3.22.1)
project(mingyp_mp3 LANGUAGES C CXX)

set(LAME_DIR ${CMAKE_CURRENT_SOURCE_DIR}/lame)

add_library(mp3lame STATIC
    ${LAME_DIR}/libmp3lame/bitstream.c
    ${LAME_DIR}/libmp3lame/encoder.c
    ${LAME_DIR}/libmp3lame/fft.c
    ${LAME_DIR}/libmp3lame/gain_analysis.c
    ${LAME_DIR}/libmp3lame/id3tag.c
    ${LAME_DIR}/libmp3lame/lame.c
    ${LAME_DIR}/libmp3lame/newmdct.c
    ${LAME_DIR}/libmp3lame/presets.c
    ${LAME_DIR}/libmp3lame/psymodel.c
    ${LAME_DIR}/libmp3lame/quantize.c
    ${LAME_DIR}/libmp3lame/quantize_pvt.c
    ${LAME_DIR}/libmp3lame/reservoir.c
    ${LAME_DIR}/libmp3lame/set_get.c
    ${LAME_DIR}/libmp3lame/tables.c
    ${LAME_DIR}/libmp3lame/takehiro.c
    ${LAME_DIR}/libmp3lame/util.c
    ${LAME_DIR}/libmp3lame/vbrquantize.c
    ${LAME_DIR}/libmp3lame/VbrTag.c
    ${LAME_DIR}/libmp3lame/version.c
)

target_include_directories(mp3lame PUBLIC
    ${LAME_DIR}
    ${LAME_DIR}/include
    ${LAME_DIR}/libmp3lame
)

target_compile_definitions(mp3lame PRIVATE LIBMP3LAME LAME_LIBRARY_BUILD STDC_HEADERS HAVE_CONFIG_H)
target_compile_options(mp3lame PRIVATE -O3 -fno-strict-aliasing -fvisibility=hidden)

add_library(mingyp_mp3 SHARED mp3_encoder_jni.cpp)
target_link_libraries(mingyp_mp3 PRIVATE mp3lame m)
target_compile_options(mingyp_mp3 PRIVATE -O2 -fvisibility=hidden)
