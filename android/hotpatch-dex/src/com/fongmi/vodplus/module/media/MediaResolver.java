package com.fongmi.vodplus.module.media;

import org.json.JSONObject;

/** 模块媒体解析（sdk 11 起，MusicK 实现）：详情恢复与取流。 */
public interface MediaResolver {

    /** 按 instanceId+mediaId 恢复媒体详情，无缓存回 null。 */
    ModuleMedia restore(String instanceId, String mediaId) throws Exception;

    /** 解析一集播放地址，回 playerContent 形状 JSON（含 url）。 */
    JSONObject resolve(String instanceId, String mediaId, String line,
            ModuleEpisode episode) throws Exception;
}
