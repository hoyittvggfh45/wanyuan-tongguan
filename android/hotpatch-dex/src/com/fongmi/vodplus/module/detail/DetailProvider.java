package com.fongmi.vodplus.module.detail;

import com.fongmi.vodplus.module.ModulePage;

/** 详情扩展提供方，回 null 表示本片不提供该区域。 */
public interface DetailProvider {
    ModulePage create(String route, DetailHost detail);
}
