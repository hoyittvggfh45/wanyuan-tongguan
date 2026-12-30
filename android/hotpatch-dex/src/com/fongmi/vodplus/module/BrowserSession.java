package com.fongmi.vodplus.module;

import org.json.JSONObject;

import java.util.Map;

/** 独立浏览器标签会话，读取在工作线程调用。 */
public interface BrowserSession extends AutoCloseable {
    JSONObject open(String url, Map<String, String> headers,
            boolean visible, long timeout) throws Exception;

    Object evaluate(String script, long timeout) throws Exception;

    JSONObject responseHeaders() throws Exception;

    String cookie(String url) throws Exception;

    void visible(boolean visible) throws Exception;

    boolean isVisible();

    @Override
    void close();
}
