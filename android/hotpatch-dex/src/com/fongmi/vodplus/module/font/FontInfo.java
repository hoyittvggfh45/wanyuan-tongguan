package com.fongmi.vodplus.module.font;

/** 字体目录条目。 */
public final class FontInfo {
    public final String id;
    public final String name;
    public final String source;
    public final boolean removable;

    public FontInfo(String id, String name, String source,
            boolean removable) {
        this.id = id;
        this.name = name;
        this.source = source;
        this.removable = removable;
    }
}
