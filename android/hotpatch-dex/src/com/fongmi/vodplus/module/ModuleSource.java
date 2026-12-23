package com.fongmi.vodplus.module;

/** 模块注册的站源声明（MusicK: musick://main）。 */
public final class ModuleSource {

    public final String moduleId;
    public final String instanceId;
    public final String name;
    public final String api;
    public final String extension;

    public ModuleSource(String moduleId, String instanceId, String name,
            String api, String extension) {
        this.moduleId = moduleId;
        this.instanceId = instanceId;
        this.name = name;
        this.api = api;
        this.extension = extension;
    }
}
