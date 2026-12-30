package com.fongmi.vodplus.module.detail;

import android.view.View;

import com.fongmi.vodplus.module.player.PlayerSurface;
import com.fongmi.vodplus.module.slot.SlotHost;

import org.json.JSONObject;

/** 当前详情快照与受控播放操作。 */
public interface DetailHost {
    JSONObject media();

    JSONObject playback();

    default View descriptionHeader() {
        return null;
    }

    /** sdk12 详情插槽，无提供方回 null。 */
    default SlotHost slots() {
        return null;
    }

    default PlayerSurface playerSurface() {
        return PlayerSurface.NONE;
    }

    void selectEpisode(int line, int episode);

    void control(String action, long value);
}
