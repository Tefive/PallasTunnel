#ifndef PALLAS_BRIDGE_H
#define PALLAS_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 日志回调：is_err != 0 表示错误行；ctx 为调用方透传上下文。
typedef void (*pallas_log_cb)(const char *msg, int is_err, void *ctx);

/// 探测：idevice → lockdown 握手 → 启动 com.apple.mobilebackup2。
/// 返回 0 成功，非 0 失败码。
int pallas_probe(const char *udid, pallas_log_cb cb, void *ctx);

/// 取 lockdown 值（malloc 字符串，调用方 free）。返回 0 成功。
int pallas_lockdown_value(const char *udid, const char *key, char **out);

/// 部分备份恢复（等价 idevicebackup2 restore --system --skip-apps）。
/// reboot != 0 时恢复后设备自动重启。返回 0 成功。
int pallas_restore(const char *backup_dir, const char *udid, int reboot, pallas_log_cb cb, void *ctx);

/// v0.1.7：真调用 C 库调试开关（链接期保留符号；dlsym 因 dead-strip 取不到）。
/// 返回位掩码：1=idevice 已开，2=usbmuxd 已开（该符号二进制包可能未导出，weak 判空）。
int pallas_enable_debug(void);

#ifdef __cplusplus
}
#endif

#endif