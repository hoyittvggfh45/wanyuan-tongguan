package com.fongmi.vodplus.module;

import java.util.Map;
import java.util.Set;

/**
 * 代理宿主（Mihomo env.proxy() 引用）：保存模块上报的
 * 连接/排除/范围状态。设备流量接管须整包 VpnService，
 * 本桩不假报已接管（connected 只记状态）。
 */
public interface ProxyHost {

    void connected(int port, boolean udp);

    void disconnected();

    void exclude(Set<String> packages);

    Set<String> excluded();

    void resumeInternal(boolean resume);

    Map<String, String> scopes();
}
