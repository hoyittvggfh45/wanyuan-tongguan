package com.fongmi.vodplus.module.media;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/** 模块推给宿主播放的媒体详情（线路+起播集）。 */
public final class ModuleMedia {

    public final String id;
    public final String title;
    public final String poster;
    public final String description;
    public final String year;
    public final List<ModuleLine> lines;
    public final String startLine;
    public final String startEpisode;

    private ModuleMedia(Builder b) {
        this.id = b.id;
        this.title = b.title;
        this.poster = b.poster;
        this.description = b.description;
        this.year = b.year;
        this.lines = Collections.unmodifiableList(
                new ArrayList<>(b.lines));
        this.startLine = b.startLine;
        this.startEpisode = b.startEpisode;
    }

    public static Builder builder() {
        return new Builder();
    }

    public static final class Builder {
        private String id = "";
        private String title = "";
        private String poster = "";
        private String description = "";
        private String year = "";
        private final List<ModuleLine> lines = new ArrayList<>();
        private String startLine = "";
        private String startEpisode = "";

        public Builder id(String id) {
            this.id = id != null ? id : "";
            return this;
        }

        public Builder title(String title) {
            this.title = title != null ? title : "";
            return this;
        }

        public Builder poster(String poster) {
            this.poster = poster != null ? poster : "";
            return this;
        }

        public Builder description(String description) {
            this.description = description != null ? description : "";
            return this;
        }

        public Builder year(String year) {
            this.year = year != null ? year : "";
            return this;
        }

        public Builder addLine(ModuleLine line) {
            if (line != null) lines.add(line);
            return this;
        }

        public Builder start(String line, String episode) {
            this.startLine = line != null ? line : "";
            this.startEpisode = episode != null ? episode : "";
            return this;
        }

        public ModuleMedia build() {
            return new ModuleMedia(this);
        }
    }
}
