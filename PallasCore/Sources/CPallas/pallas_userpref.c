/* Pallas 的 userpref 覆盖实现（v0.2.8）
 *
 * 问题：libimobiledevice 开 TLS 时要读“宿主配对记录”，路径写死在
 *       /var/db/Apple/Lockdown/<UDID>.plist（userpref.c 里 __APPLE__ 分支），
 *       iOS 沙箱里这个目录既不存在也写不进去 → idevice_connection_enable_ssl
 *       必然失败 → StartSession 开 SSL 就断。
 *
 * 做法：把 userpref.o 里被引用的那组符号全部由本文件提供（全都能对上，
 *       链接器就不再从静态库里取 userpref.o），配对记录改从 App 容器里读。
 *       路径由 Swift 侧通过环境变量传入：
 *         PALLAS_PAIRING_PATH  配对文件（.mobiledevicepairing）绝对路径
 *         PALLAS_LOCKDOWN_DIR  可写目录（回退用）
 *
 * 全程只有“读配对文件”这一个动作有实际逻辑，其余为防空实现。
 * 注意：函数签名必须与 userpref.h 完全一致（enum 一律按 int）。 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <unistd.h>

typedef void *plist_t;

/* libplist（同包里已链接）。2.3 起多一个 format 出参；老版本只吃 3 个参数，
 * 多传一个寄存器参数对 ABI 无害，返回值一律不看，只判出参是否为空。 */
void plist_from_memory(const char *data, uint32_t len, plist_t *plist, void *format);

static const char *g_cfg_dir = NULL;

const char *userpref_get_config_dir(void) {
    if (!g_cfg_dir) {
        const char *d = getenv("PALLAS_LOCKDOWN_DIR");
        g_cfg_dir = (d && d[0]) ? d : "/tmp/pallas-lockdown";
    }
    return g_cfg_dir;
}

/* 我们始终由 Swift 显式传 SystemBUID，这个读取接口用不到 */
int userpref_read_system_buid(char **system_buid) {
    if (system_buid) *system_buid = NULL;
    return -1;
}

/* 关键：把 App 里的配对文件读成 plist 交回库 */
int userpref_read_pair_record(const char *udid, plist_t *pair_record) {
    if (pair_record) *pair_record = NULL;
    const char *path = getenv("PALLAS_PAIRING_PATH");
    if (!path || !path[0]) {
        fprintf(stderr, "[Pallas/userpref] PALLAS_PAIRING_PATH 未设置\n");
        return -1;
    }
    FILE *fp = fopen(path, "rb");
    if (!fp) {
        fprintf(stderr, "[Pallas/userpref] 打不开配对文件 %s (errno=%d)\n", path, errno);
        return -1;
    }
    fseek(fp, 0, SEEK_END);
    long n = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    if (n <= 0 || n > 1024 * 1024) { fclose(fp); return -1; }
    char *buf = (char *)malloc((size_t)n);
    if (!buf) { fclose(fp); return -1; }
    size_t got = fread(buf, 1, (size_t)n, fp);
    fclose(fp);
    if (got != (size_t)n) { free(buf); return -1; }

    plist_t pl = NULL;
    plist_from_memory(buf, (uint32_t)n, &pl, NULL);
    free(buf);
    if (!pl) {
        fprintf(stderr, "[Pallas/userpref] 配对文件解析失败（%ld 字节）\n", n);
        return -1;
    }
    *pair_record = pl;
    fprintf(stderr, "[Pallas/userpref] 已从 App 容器加载配对记录 %ld 字节（udid=%s）\n", n, udid ? udid : "?");
    return 0;
}

/* 顶层配对流程不用（我们跳过 ValidatePair），留空实现 */
int userpref_save_pair_record(const char *udid, uint32_t device_id, plist_t pair_record) {
    (void)udid; (void)device_id; (void)pair_record;
    return -1;
}

int userpref_delete_pair_record(const char *udid) {
    (void)udid;
    return -1;
}
