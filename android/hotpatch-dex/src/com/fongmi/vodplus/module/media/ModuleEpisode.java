package com.fongmi.vodplus.module.media;

import org.json.JSONObject;

/** 模块媒体的一集（direct 直链 / dynamic 动态解析）。 */
public final class ModuleEpisode {

    public final String id;
    public final String label;
    public final String resource;
    public final boolean dynamic;
    public JSONObject options;

    private ModuleEpisode(String id, String label, String resource,
            boolean dynamic) {
        this.id = id;
        this.label = label;
        this.resource = resource;
        this.dynamic = dynamic;
    }

    public static ModuleEpisode direct(String id, String label,
            String resource) {
        return new ModuleEpisode(id, label, resource, false);
    }

    public static ModuleEpisode dynamic(String id, String label,
            String resource) {
        return new ModuleEpisode(id, label, resource, true);
    }

    public ModuleEpisode options(JSONObject options) {
        this.options = options;
        return this;
    }
}
