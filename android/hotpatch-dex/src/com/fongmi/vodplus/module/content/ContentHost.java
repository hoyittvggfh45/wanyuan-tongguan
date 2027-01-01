package com.fongmi.vodplus.module.content;

import org.json.JSONObject;

/** sdk11 内容处理会话。 */
public interface ContentHost {
    String handler();

    String route();

    String type();

    String site();

    String id();

    String title();

    String poster();

    JSONObject item();

    JSONObject queue(int offset, int limit) throws Exception;

    JSONObject detail() throws Exception;

    JSONObject resolve(String flag, String episode) throws Exception;

    long progress();

    void saveProgress(long position);

    MusicHost music();

    void openOriginal();
}
