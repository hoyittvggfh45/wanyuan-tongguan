package com.fongmi.vodplus.module.settings;

import org.json.JSONObject;

/** 宿主配置读取与切换。 */
public interface ConfigHost {
    JSONObject snapshot() throws Exception;

    JSONObject execute(String action, JSONObject arguments) throws Exception;

    default void activateAsset(String path, String name) throws Exception {
        throw new UnsupportedOperationException("宿主未提供配置激活");
    }

    default void activateJson(JSONObject config, String name)
            throws Exception {
        throw new UnsupportedOperationException("宿主未提供配置激活");
    }

    default void restorePrevious() throws Exception {
        throw new UnsupportedOperationException("宿主未提供配置恢复");
    }
}
