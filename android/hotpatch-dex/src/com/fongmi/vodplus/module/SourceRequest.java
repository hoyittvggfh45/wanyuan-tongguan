package com.fongmi.vodplus.module;

/** 宿主向模块引擎要站源时的请求描述（字段照模块 dex 引用）。 */
public final class SourceRequest {

    public final String key;
    public final String api;
    public final String extension;
    public final String jar;
    public final String language;

    public SourceRequest(String key, String api, String extension,
            String jar, String language) {
        this.key = key;
        this.api = api;
        this.extension = extension;
        this.jar = jar;
        this.language = language;
    }
}
