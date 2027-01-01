package com.fongmi.vodplus.module.settings;

import org.json.JSONArray;
import org.json.JSONObject;

/** 宿主公开设置。 */
public interface SettingsHost {
    JSONArray list() throws Exception;

    JSONObject update(JSONObject values) throws Exception;

    JSONObject theme() throws Exception;

    void applyTheme(JSONObject theme) throws Exception;

    void resetTheme();
}
