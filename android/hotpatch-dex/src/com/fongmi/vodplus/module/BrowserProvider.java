package com.fongmi.vodplus.module;

/** 模块浏览器能力声明。 */
public interface BrowserProvider {
    BrowserSession create(String owner) throws Exception;

    boolean showVerificationWindow();

    int tabLimit();
}
