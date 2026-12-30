package com.fongmi.vodplus.module.player;

/** 宿主播放器展示布局请求，尺寸 dp。 */
public final class PlayerLayout {
    public enum Mode {
        INLINE, FLOATING, LEFT, RIGHT
    }

    public enum Anchor {
        TOP_LEFT, TOP_RIGHT, BOTTOM_LEFT, BOTTOM_RIGHT, CENTER
    }

    public final Mode mode;
    public final Anchor anchor;
    public final boolean visible;
    public final Integer backdrop;
    public final int x;
    public final int y;
    public final int width;
    public final int height;
    public final int radius;
    public final int duration;

    private PlayerLayout(Builder b) {
        if (b.mode == null || b.anchor == null || b.width < 0
                || b.height < 0 || b.radius < 0 || b.duration < 0
                || b.duration > 2000 || b.width > 8192 || b.height > 8192
                || Math.abs((long) b.x) > 8192
                || Math.abs((long) b.y) > 8192 || b.radius > 4096) {
            throw new IllegalArgumentException("播放器布局参数超出范围");
        }
        mode = b.mode;
        anchor = b.anchor;
        visible = b.visible;
        backdrop = b.backdrop;
        x = b.x;
        y = b.y;
        width = b.width;
        height = b.height;
        radius = b.radius;
        duration = b.duration;
    }

    public static Builder builder() {
        return new Builder();
    }

    public static final class Builder {
        private Mode mode = Mode.INLINE;
        private Anchor anchor = Anchor.TOP_LEFT;
        private boolean visible = true;
        private Integer backdrop;
        private int x;
        private int y;
        private int width;
        private int height;
        private int radius;
        private int duration;

        public Builder mode(Mode value) {
            mode = value;
            return this;
        }

        public Builder anchor(Anchor value) {
            anchor = value;
            return this;
        }

        public Builder position(int x, int y) {
            this.x = x;
            this.y = y;
            return this;
        }

        public Builder size(int width, int height) {
            this.width = width;
            this.height = height;
            return this;
        }

        public Builder radius(int radius) {
            this.radius = radius;
            return this;
        }

        public Builder backdrop(int argb) {
            backdrop = argb;
            return this;
        }

        public Builder visible(boolean visible) {
            this.visible = visible;
            return this;
        }

        public Builder animate(int milliseconds) {
            duration = milliseconds;
            return this;
        }

        public PlayerLayout build() {
            return new PlayerLayout(this);
        }
    }
}
