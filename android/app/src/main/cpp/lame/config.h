// LAME 编码器在 Android NDK 上的静态配置头；只启用编码所需的 C 标准库与平台宏，关闭解码和汇编扩展。
#ifndef MINGYP_LAME_CONFIG_H
#define MINGYP_LAME_CONFIG_H

#define STDC_HEADERS 1
#define HAVE_STDINT_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_STRINGS_H 1
#define HAVE_MEMORY_H 1
#define HAVE_LIMITS_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FCNTL_H 1
#define HAVE_UNISTD_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TYPES_H 1
#define HAVE_SYS_TIME_H 1
#define TIME_WITH_SYS_TIME 1
#define HAVE_GETTIMEOFDAY 1
#define HAVE_ALLOCA 1
#define HAVE_ALLOCA_H 1

#define HAVE_INT8_T 1
#define HAVE_INT16_T 1
#define HAVE_INT32_T 1
#define HAVE_INT64_T 1
#define HAVE_UINT8_T 1
#define HAVE_UINT16_T 1
#define HAVE_UINT32_T 1
#define HAVE_UINT64_T 1

#define SIZEOF_SHORT 2
#define SIZEOF_INT 4
#define SIZEOF_FLOAT 4
#define SIZEOF_DOUBLE 8
// 32 位 armeabi-v7a 的 long 是 4 字节，64 位 arm64-v8a 是 8 字节，按编译目标区分。
#if defined(__LP64__)
#define SIZEOF_LONG 8
#else
#define SIZEOF_LONG 4
#endif

#define VERSION "3.100"
#define PACKAGE_VERSION "3.100"
#define PACKAGE_NAME "lame"

// 官方 autotools 构建默认开启快速对数查表；这两个浮点 typedef 由 configure 写入 config.h。
#define USE_FAST_LOG 1
typedef float ieee754_float32_t;
typedef double ieee754_float64_t;

#endif
