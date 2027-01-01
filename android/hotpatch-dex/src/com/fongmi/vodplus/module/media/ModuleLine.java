package com.fongmi.vodplus.module.media;

import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

/** 模块媒体的一条播放线路（集列表）。 */
public final class ModuleLine {

    public final String name;
    public final List<ModuleEpisode> episodes;

    private ModuleLine(String name, List<ModuleEpisode> episodes) {
        this.name = name;
        this.episodes = Collections.unmodifiableList(episodes);
    }

    public static Builder builder(String name) {
        return new Builder(name);
    }

    public static final class Builder {
        private final String name;
        private final List<ModuleEpisode> episodes = new ArrayList<>();

        private Builder(String name) {
            this.name = name;
        }

        public Builder addEpisode(String id, String label, String url) {
            return addEpisode(ModuleEpisode.direct(id, label, url));
        }

        public Builder addEpisode(ModuleEpisode episode) {
            if (episode != null) episodes.add(episode);
            return this;
        }

        public ModuleLine build() {
            return new ModuleLine(name, new ArrayList<>(episodes));
        }
    }
}
