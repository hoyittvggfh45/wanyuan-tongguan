package com.fongmi.vodplus.module;

import android.content.Context;
import android.os.Bundle;

import java.io.File;

/** VPM 模块运行环境，attach 时注入，页面经 PageHost.environment() 取。 */
public interface ModuleEnvironment {

    /**
     * 当前 Activity context（无 Activity 时回 applicationContext）。
     * 动态取活值，Activity 重建后不指向旧窗口；要长期持有请
     * 自行 getApplicationContext()。
     */
    Context context();

    /** 模块私有数据目录（Dart 落盘侧给定），已建好可写。 */
    File dataDirectory();

    /**
     * 模块 id（清单 id，唱KTV org.local.ktv 引用）：宿主
     * EnvImpl 回真 id，旧实现/测试桩缺省回空串不崩。
     */
    default String moduleId() {
        return "";
    }

    /** 宿主服务（sdk 11）：注册站源等；旧模块不调。 */
    default HostServices host() {
        return source -> { };
    }

    /**
     * 模块原包文件（package.vpm，sdk 11）：带原生后端的模块
     * 自解压 lib 条目兜底；无包回 null。
     */
    default File archive() {
        return null;
    }

    /**
     * 原生库目录（lib/arm64-v8a，sdk 11）：Dart 落盘侧已把
     * 包内 .so 落好给可执行位，模块直接拉起后端进程。
     */
    default File nativeDirectory() {
        return null;
    }

    /**
     * 模块 assets 目录（劳动光荣/猫源引擎引用，2026-12-24
     * 审计缺口打开黑屏）：宿主 EnvImpl 回模块根 assets/，
     * 旧实现缺省回 dataDirectory 下 assets 不崩。
     */
    default File assetsDirectory() {
        File data = dataDirectory();
        return data == null ? null : new File(data, "assets");
    }

    /**
     * 代理宿主（Mihomo 引用）：宿主回状态桩，设备流量
     * 接管须整包 VpnService，不假报已接管。
     */
    default ProxyHost proxy() {
        return null;
    }

    /** 宿主能力探测（sdk 11）：未知能力回 false。 */
    default boolean supports(String capability) {
        return false;
    }

    /** 设备架构（sdk12 清单 abi 口径），本机 arm64-v8a。 */
    default String abi() {
        return "arm64-v8a";
    }

    /** sdk12 后台/定时任务与网络变化，宿主真实现。 */
    default ModuleTasks tasks() {
        throw new UnsupportedOperationException("宿主未提供后台任务");
    }

    /** sdk12 VPN 恢复：无整包 VpnService 时回不可用桩。 */
    default VpnRestore vpn() {
        return new VpnRestore() {
            @Override
            public boolean isAuthorized() {
                return false;
            }

            @Override
            public boolean isRunning() {
                return false;
            }

            @Override
            public boolean isAllowed() {
                return false;
            }

            @Override
            public Result restore(Bundle options) {
                return Result.UNAVAILABLE;
            }

            @Override
            public void stop() {
            }
        };
    }

    /**
     * 演员库宿主桥（批1）：仅演员库插件可用，宿主真实现
     * 转发 Dart 桥；其余宿主/模块缺省抛不支持，插件先
     * supports("actress.host.v1") 探测。
     */
    default com.fongmi.vodplus.module.actress.ActressHost actress() {
        throw new UnsupportedOperationException("当前宿主不支持演员库宿主桥");
    }

    default com.fongmi.vodplus.module.catalog.CatalogHost catalog() {
        throw new UnsupportedOperationException("当前宿主不支持内容服务");
    }

    default com.fongmi.vodplus.module.settings.SettingsHost settings() {
        throw new UnsupportedOperationException("当前宿主不支持设置服务");
    }

    default com.fongmi.vodplus.module.settings.ConfigHost config() {
        throw new UnsupportedOperationException("当前宿主不支持配置服务");
    }

    default com.fongmi.vodplus.module.font.FontHost fonts() {
        throw new UnsupportedOperationException("当前宿主不支持字体服务");
    }
}
