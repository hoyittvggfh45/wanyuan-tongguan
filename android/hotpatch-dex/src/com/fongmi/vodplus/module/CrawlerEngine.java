package com.fongmi.vodplus.module;

import com.github.catvod.crawler.Spider;

/**
 * 模块站源引擎（sdk 11 起，MusicK 实现）：宿主按 SourceRequest
 * 问 supports，命中后 create 出 Spider 走标准站源链。Spider
 * 基类在整包里，热补丁 dex 只引用不打包，运行时父加载器提供。
 */
public interface CrawlerEngine {

    boolean supports(SourceRequest request);

    Spider create(SourceRequest request);

    /** 配置归一化钩子；回 null 表示不改。 */
    default String normalizeConfig(String config, String url) {
        return null;
    }
}
