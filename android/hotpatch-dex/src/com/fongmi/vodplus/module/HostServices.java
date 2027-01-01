package com.fongmi.vodplus.module;

/**
 * 宿主服务（sdk 11 起，MusicK v0.3.46 引用）：模块 attach 时
 * 经 ModuleEnvironment.host() 注册自己的站源。签名照模块 dex
 * 实际引用定版，改名模块即加载失败。
 */
public interface HostServices {

    /** 注册模块站源（同 moduleId+instanceId 重复注册覆盖）。 */
    void registerSource(ModuleSource source);

    /** 注销模块站源（dr引擎/猫源引擎引用）：宿主摘站源行。 */
    default void removeSource(String moduleId, String instanceId) {
    }

    /** 打开模块页（dr引擎引用）：宿主切核心模块区展开。 */
    default void showModulePage(String moduleId, String route,
            String title) {
    }

    default void log(String moduleId, String message) {
        android.util.Log.i("VpmModule", moduleId + " " + message);
    }

    /** 宿主代发 HTTP 请求（工作线程调用），回响应正文。 */
    default String request(String method, String url,
            java.util.Map<String, String> headers, String body)
            throws Exception {
        java.net.HttpURLConnection conn = (java.net.HttpURLConnection)
                new java.net.URL(url).openConnection();
        conn.setConnectTimeout(15000);
        conn.setReadTimeout(30000);
        conn.setRequestMethod(method == null ? "GET" : method);
        if (headers != null) {
            for (java.util.Map.Entry<String, String> e
                    : headers.entrySet()) {
                conn.setRequestProperty(e.getKey(), e.getValue());
            }
        }
        if (body != null && !body.isEmpty()) {
            conn.setDoOutput(true);
            try (java.io.OutputStream out = conn.getOutputStream()) {
                out.write(body.getBytes(java.nio.charset.StandardCharsets.UTF_8));
            }
        }
        try (java.io.InputStream in = conn.getResponseCode() >= 400
                ? conn.getErrorStream() : conn.getInputStream()) {
            if (in == null) return "";
            java.io.ByteArrayOutputStream buf =
                    new java.io.ByteArrayOutputStream();
            byte[] chunk = new byte[8192];
            int n;
            while ((n = in.read(chunk)) >= 0) buf.write(chunk, 0, n);
            return buf.toString("UTF-8");
        } finally {
            conn.disconnect();
        }
    }
}
