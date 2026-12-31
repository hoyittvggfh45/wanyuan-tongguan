package com.fongmi.vodplus.module.actress;

import java.util.function.Consumer;

/**
 * 演员库插件宿主桥（2026-12-31 批1定版）：插件经
 * ModuleEnvironment.actress() 拿本接口，call 转发壳
 * Dart 宿主桥（actress_plugin_host），方法表见工地
 * HOST_API.md。仅演员库插件（com.fanren.actress）
 * 可调，其余模块调用回错误 JSON。
 *
 * 参数与结果都是 JSON 字符串：argsJson 为参数对象，
 * callback 回 {"ok":true,"data":...} 或
 * {"ok":false,"error":"中文原因"}，回调在主线程。
 * 耗时方法（db.importOnline/magnet.start/storage.copy）
 * 内部异步，callback 到达即终局或已发起（见方法表）。
 */
public interface ActressHost {

    void call(String method, String argsJson,
            Consumer<String> callback);
}
