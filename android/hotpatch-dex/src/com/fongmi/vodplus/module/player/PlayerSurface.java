package com.fongmi.vodplus.module.player;

import java.util.function.Consumer;

/** 当前页播放器外观控制，无可用面回 NONE。 */
public interface PlayerSurface {
    PlayerSurface NONE = new PlayerSurface() {
    };

    default boolean available() {
        return false;
    }

    default boolean apply(PlayerLayout layout) {
        return false;
    }

    default void reset() {
    }

    default AutoCloseable observe(Consumer<Viewport> listener) {
        return () -> {
        };
    }

    final class Viewport {
        public final int width;
        public final int height;
        public final int scrollY;
        public final boolean fullscreen;

        public Viewport(int width, int height, int scrollY,
                boolean fullscreen) {
            this.width = width;
            this.height = height;
            this.scrollY = scrollY;
            this.fullscreen = fullscreen;
        }
    }
}
