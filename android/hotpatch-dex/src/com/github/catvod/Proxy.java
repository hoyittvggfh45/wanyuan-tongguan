package com.github.catvod;

/**
 * FongMiTV 本地代理端口契约（2026-12-30 用户上传
 * drengine v1.7.15 令引擎更新，dex 引用核对发现）：
 * dr引擎 DrSpider.proxyUrl() 自有本地代理起不来时兜底
 * 调 Proxy.getPort() 拼 http://127.0.0.1:<port>/proxy?do=dr，
 * 宿主此前没有这个类，兜底路 NoClassDefFound 被吞后
 * 写死 9978，壳代理实际端口不在 9978 时封面/播放代理
 * 全落空。端口由 Dart 本地媒体代理实际监听口经
 * loadModule/engineCall 的 proxyPort 参数写入，缺省
 * 9978 与 FongMiTV 约定一致。
 */
public final class Proxy {

    private static volatile int port = 9978;

    private Proxy() {
    }

    public static int getPort() {
        return port;
    }

    public static void setPort(int value) {
        if (value > 0 && value < 65536) {
            port = value;
        }
    }
}
