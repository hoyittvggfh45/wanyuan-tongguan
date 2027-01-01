package com.fongmi.vodplus.module;

import com.github.catvod.crawler.Spider;

/**
 * 模块站源引擎（sdk 11 起，MusicK 实现）：宿主按 SourceRequest
 * 问 supports，命中后 create 出 Spider 走标准站源链。Spider
 * 基类随热补丁 dex 一起打包（旧整包里它被 R8 改名、按原名
 * 解析不到，2026-12-23 MusicK 真机打开失败定根）；今后整包
 * 已保名，parent-first 先用包内那份。
 */
public interface CrawlerEngine {

    boolean supports(SourceRequest request);

    Spider create(SourceRequest request);

    /** 配置归一化钩子；回 null 表示不改。 */
    default String normalizeConfig(String config, String url) {
        return null;
    }

    default PlaybackSession playback(String instanceId, String itemId,
            String reference) {
        return null;
    }

    default void release(String key) {
    }

    default void clear() {
    }

    default void recent(String key) {
    }

    default Object[] proxy(String protocol,
            java.util.Map<String, String> parameters) throws Exception {
        return null;
    }

    default boolean isReadingSource(String api) {
        return false;
    }
}
