/* config.h — libFLAC 1.5.0 for Sylara-iOS（FLACCore static target）
 *
 * 官方构建由 cmake/configure 生成此文件；我们不走 cmake，手工提供。
 * 通过 -DHAVE_CONFIG_H + HEADER_SEARCH_PATHS 引入。所有配置宏集中在此，
 * 避免经 OTHER_CFLAGS 传字符串宏时引号被构建链吃掉（PACKAGE_VERSION
 * 变成裸 1.5.0 → invalid suffix '.0' 的教训）。
 */
#ifndef SYLARA_FLAC_CONFIG_H
#define SYLARA_FLAC_CONFIG_H

#define PACKAGE_VERSION "1.5.0"
#define VERSION "1.5.0"

/* 只解 FLAC，无 Ogg 容器支持。该宏被代码级引用
 * （FLAC_API_SUPPORTS_OGG_FLAC = FLAC__HAS_OGG / if(FLAC__HAS_OGG == 0)）。 */
#define FLAC__HAS_OGG 0

#define HAVE_STDINT_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_LROUND 1

#endif /* SYLARA_FLAC_CONFIG_H */
