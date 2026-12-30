package com.fongmi.vodplus.module;

import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;

/** sdk12 模块任务：宿主按模块管理，停用/卸载后旧句柄失效。 */
public interface ModuleTasks {
    interface Handle extends AutoCloseable {
        void cancel();

        @Override
        default void close() {
            cancel();
        }
    }

    boolean isActive();

    default Handle execute(Runnable action) {
        return schedule(action, 0, TimeUnit.MILLISECONDS);
    }

    Handle schedule(Runnable action, long delay, TimeUnit unit);

    /** 同一任务不重叠，错过周期合并。 */
    Handle scheduleAtFixedRate(Runnable action, long delay, long period,
            TimeUnit unit);

    /** 首次订阅与默认网络变化时后台通知是否有网络。 */
    Handle onNetworkChanged(Consumer<Boolean> listener);

    void cancelAll();
}
