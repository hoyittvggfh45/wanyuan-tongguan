package com.fongmi.vodplus.module;

/** 播放会话上报，位置毫秒。 */
public interface PlaybackSession {
    enum Event {
        START, PROGRESS, STOP
    }

    void report(Event event, long positionMs, boolean paused);
}
