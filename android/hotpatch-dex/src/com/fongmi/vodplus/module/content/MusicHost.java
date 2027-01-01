package com.fongmi.vodplus.module.content;

/** 宿主音乐播放控制。 */
public interface MusicHost {
    boolean active();

    boolean playing();

    String title();

    String artist();

    String artwork();

    int index();

    long position();

    long duration();

    void toggle();

    void previous();

    void next();

    void seek(long milliseconds);

    void select(int index);

    void stop();
}
