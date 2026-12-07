#ifndef PALLAS_BRIDGE_H
#define PALLAS_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 日志回调：is_err != 0 表示错误行；ctx 为调用方透传上下文。
typedef void (*pallas_log_cb)(const char *msg, int is_err, void *ctx);

/// v0.3.1：自建 lockdown 会话用到的服务描述符。
/// 布局必须与库里的 struct lockdownd_service_descriptor 一致（port/ssl_enabled/identifier），
/// 因为我们会把它直接传给 mobilebackup2_client_new / afc_client_new。
typedef struct pallas_svc {
    uint16_t port;
    uint8_t ssl_enabled;
    char *identifier;
} pallas_svc_t;

/// 探测：idevice → lockdown 握手 → 启动 com.apple.mobilebackup2。
/// 返回 0 成功，非 0 失败码。
int pallas_probe(const char *udid, pallas_log_cb cb, void *ctx);

/// v0.3.12：服务分级探测——给定设备与服务描述符建立连接（含 TLS），0 表示通。
/// 用来判定「本机自连一律被拒」vs「按服务分级」。不释放客户端（半初始化 free 会 abort）。
int pallas_svc_tls_probe(void *device, pallas_svc_t *svc);

/// v0.3.13：真实首包探测——真的向服务要数据。mode：backup2 用 0=被动等首包，1=主动发版本交换。
int pallas_svc_proto_probe(void *device, pallas_svc_t *svc, int mode);

/// 取 lockdown 值（malloc 字符串，调用方 free）。返回 0 成功。
int pallas_lockdown_value(const char *udid, const char *key, char **out);

/// 部分备份恢复（等价 idevicebackup2 restore --system --skip-apps）。
/// reboot != 0 时恢复后设备自动重启。返回 0 成功。
/* system=1 走系统域（--system），system=0 走用户域。
 * v0.3.30：域这一维与 reboot 是独立的两条轴，系统域+重启时设备不来要文件，
 * 需要用户域+重启这条从没走过的组合。 */
int pallas_restore(const char *backup_dir, const char *udid, int reboot, int system, pallas_log_cb cb, void *ctx);

/// v0.2.1：设置配对记录里的 SystemBUID（StartSession 用），跳过 ValidatePair 的前提。
void pallas_set_system_buid(const char *buid);

/// v0.1.7：开 libimobiledevice 调试（stderr → pallas.log）；返回 1 表示已调用。
/// 注意：usbmuxd_set_debug_level 不在该二进制包导出符号内，故不再引用。
int pallas_enable_debug(void);

/// v0.3.0：安装崩溃信号处理器，崩溃时把调用栈写进 pallas.log。
void pallas_install_crash_handler(void);

#ifdef __cplusplus
}
#endif

#endif
