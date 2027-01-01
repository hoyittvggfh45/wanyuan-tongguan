package com.fongmi.vodplus.module.slot;

import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.Set;

/** 插槽提供方公开信息。 */
public final class SlotInfo {
    public static final String SHEET = "sheet";
    public static final String INLINE = "inline";
    public static final String PAGE = "page";

    public final String moduleId;
    public final String moduleName;
    public final String position;
    public final String route;
    public final String title;
    public final int order;
    public final Set<String> presentations;

    public SlotInfo(String moduleId, String moduleName, String position,
            String route, String title, int order,
            Set<String> presentations) {
        this.moduleId = moduleId;
        this.moduleName = moduleName;
        this.position = position;
        this.route = route;
        this.title = title;
        this.order = order;
        this.presentations = Collections.unmodifiableSet(
                new LinkedHashSet<>(presentations));
    }

    public boolean supports(String mode) {
        return presentations.contains(mode);
    }
}
