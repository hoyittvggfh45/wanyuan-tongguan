package com.fongmi.vodplus.module.catalog;

import org.json.JSONArray;
import org.json.JSONObject;

import java.util.Map;

/** 内容查询服务，耗时调用放 PageHost.request。 */
public interface CatalogHost {
    String currentSite();

    JSONArray sites() throws Exception;

    JSONObject home(String site) throws Exception;

    JSONObject category(String site, String typeId, int page,
            Map<String, String> filters) throws Exception;

    JSONObject search(String site, String keyword, int page) throws Exception;

    JSONObject detail(String site, String mediaId) throws Exception;

    JSONObject recommend(String site, String mediaId, int page)
            throws Exception;

    JSONArray history(int limit) throws Exception;

    JSONArray favorites(int limit) throws Exception;

    void removeHistory(String key) throws Exception;

    boolean isFavorite(String site, String mediaId) throws Exception;

    void addFavorite(String site, String mediaId, String title,
            String poster) throws Exception;

    void deleteFavorite(String site, String mediaId) throws Exception;

    void removeFavorite(String key) throws Exception;

    JSONArray liveGroups() throws Exception;

    JSONArray programs(String group, String channel) throws Exception;

    JSONArray liveLines() throws Exception;
}
