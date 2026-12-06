/* Pallas 恢复会话：libimobiledevice mobilebackup2 对话的 C 移植。
 * 对话流程与 libimobiledevice tools/idevicebackup2.c 的 do_restore 一致：
 *   version_exchange → send_request("Restore") → DLMessage* 循环 → ProcessMessage。
 * 连接经同进程 minimuxer 设置的 USBMUXD_SOCKET_ADDRESS 假 usbmuxd 走回环隧道。
 * 枚举一律按 int 声明（C 枚举 ABI 即 int），避免依赖头文件。
 */
#include "pallas_bridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>
#include <errno.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <unistd.h>

typedef struct idevice_int *idevice_t;
typedef struct lockdownd_client_int *lockdownd_client_t;
typedef struct lockdownd_service_descriptor_int *lockdownd_service_descriptor_t;
typedef struct mobilebackup2_client_int *mobilebackup2_client_t;
typedef struct afc_client_int *afc_client_t;
typedef struct plist_st *plist_t;

/* pallas_userpref.c：从 App 内的配对文件读字符串字段（返回 malloc 副本） */
char *pallas_pairing_string(const char *key);

/* idevice / lockdown */
int idevice_new_with_options(idevice_t *device, const char *udid, int options);
void idevice_free(idevice_t device);
void idevice_set_debug_level(int level);
/* 注意：usbmuxd_set_debug_level 该二进制包不导出（build19/20 两次链接实测），
 * weak_import 亦不被链接器放行 → 一律不引用，只用 idevice 级调试。 */
int lockdownd_client_new_with_handshake(idevice_t device, lockdownd_client_t *client, const char *label);
int lockdownd_client_new(idevice_t device, lockdownd_client_t *client, const char *label);
/* 注意：第 2 参是 HostID（不是 SystemBUID），第 4 参是 int*（不是 unsigned char*）。
 * v0.2.8 传错这两个参数 → 写坏栈 → 返回 505886624 并闪退。 */
int lockdownd_start_session(lockdownd_client_t client, const char *host_id, char **session_id, int *ssl_enabled);
void lockdownd_client_free(lockdownd_client_t client);
int lockdownd_start_service(lockdownd_client_t client, const char *identifier, lockdownd_service_descriptor_t *service);
void lockdownd_service_descriptor_free(lockdownd_service_descriptor_t service);
int lockdownd_get_value(lockdownd_client_t client, const char *domain, const char *key, plist_t *value);

/* mobilebackup2 */
int mobilebackup2_client_new(idevice_t device, lockdownd_service_descriptor_t service, mobilebackup2_client_t *client);
void mobilebackup2_client_free(mobilebackup2_client_t client);
int mobilebackup2_version_exchange(mobilebackup2_client_t client, double local_versions[], char count, double *remote_version);
int mobilebackup2_send_request(mobilebackup2_client_t client, const char *request, const char *target_identifier, const char *source_identifier, plist_t options);
int mobilebackup2_receive_message(mobilebackup2_client_t client, plist_t *message, char **dlmessage);
int mobilebackup2_send_raw(mobilebackup2_client_t client, const char *data, uint32_t length, uint32_t *bytes);
int mobilebackup2_receive_raw(mobilebackup2_client_t client, char *data, uint32_t length, uint32_t *bytes);
int mobilebackup2_send_status_response(mobilebackup2_client_t client, int status_code, const char *status_message, plist_t status_dict);

/* afc（仅同步锁，best-effort） */
int afc_client_new(idevice_t device, lockdownd_service_descriptor_t service, afc_client_t *client);
void afc_client_free(afc_client_t client);
int afc_file_open(afc_client_t client, const char *filename, int filemode, uint64_t *handle);
int afc_file_lock(afc_client_t client, uint64_t handle, int operation);
int afc_file_close(afc_client_t client, uint64_t handle);

/* plist */
plist_t plist_new_dict(void);
plist_t plist_new_array(void);
plist_t plist_new_string(const char *val);
plist_t plist_new_bool(int val);
plist_t plist_new_uint(uint64_t val);
void plist_dict_set_item(plist_t node, const char *key, plist_t item);
void plist_array_append_item(plist_t node, plist_t item);
plist_t plist_array_get_item(plist_t node, uint32_t n);
uint32_t plist_array_get_size(plist_t node);
plist_t plist_dict_get_item(plist_t node, const char *key);
void plist_get_string_val(plist_t node, char **val);
void plist_get_uint_val(plist_t node, uint64_t *val);
void plist_free(plist_t node);
typedef void *plist_dict_iter;
void plist_dict_new_iter(plist_t node, plist_dict_iter *iter);
void plist_dict_next_item(plist_t node, plist_dict_iter iter, char **key, plist_t *val);

#define LOOKUP_USBmux_NETWORK 3   /* IDEVICE_LOOKUP_USBMUX | IDEVICE_LOOKUP_NETWORK */
#define CODE_SUCCESS   0x00
#define CODE_ERROR_LOCAL 0x06
#define CODE_ERROR_REMOTE 0x0b
#define CODE_FILE_DATA 0x0c

static pallas_log_cb g_cb;
static void *g_ctx;
static void logmsg(int err, const char *fmt, ...) {
    if (!g_cb) return;
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    g_cb(buf, err, g_ctx);
}

static void be32(uint32_t v, char out[4]) {
    uint32_t n = htonl(v);
    memcpy(out, &n, 4);
}
static uint32_t rd32(const char *p) {
    uint32_t n;
    memcpy(&n, p, 4);
    return ntohl(n);
}

static int send_all(mobilebackup2_client_t mb2, const char *data, uint32_t len) {
    uint32_t sent = 0;
    int err = mobilebackup2_send_raw(mb2, data, len, &sent);
    return (err == 0 && sent == len) ? 0 : -1;
}

/* 打开设备连接 + lockdown 握手
 * v0.2.1：真机实测 ValidatePair（5008 字节大包）会被设备 RST（局域网/隧道都一样），
 * 而 QueryType + StartSession 正常。故不再用 lockdownd_client_new_with_handshake，
 * 改为 lockdownd_client_new + lockdownd_start_session，跳过 ValidatePair。
 * 附带好处：绕开该库握手失败路径上的 free 野指针缺陷（此前闪退的根因）。 */
static char g_system_buid[128];

void pallas_set_system_buid(const char *buid) {
    if (!buid) { g_system_buid[0] = '\0'; return; }
    strncpy(g_system_buid, buid, sizeof(g_system_buid) - 1);
    g_system_buid[sizeof(g_system_buid) - 1] = '\0';
}

/* v0.2.4：直接问假 usbmuxd 要一次设备列表，把原文打进日志。
 * 目的是让日志自带证据：列表是空表、还是有设备但 UDID 不匹配，一眼就能分辨。 */
static void dump_mux_devices(void) {
    const char *addr = getenv("USBMUXD_SOCKET_ADDRESS");
    if (!addr || !*addr) { logmsg(1, "直查 usbmuxd：地址未设置"); return; }
    const char *colon = strrchr(addr, ':');
    if (!colon) { logmsg(1, "直查 usbmuxd：地址异常 %s", addr); return; }
    char host[64];
    size_t hl = (size_t)(colon - addr);
    if (hl >= sizeof(host)) hl = sizeof(host) - 1;
    memcpy(host, addr, hl); host[hl] = 0;
    int port = atoi(colon + 1);

    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) { logmsg(1, "直查 usbmuxd：socket errno=%d", errno); return; }
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, host, &sa.sin_addr) != 1) { logmsg(1, "直查 usbmuxd：地址解析失败 %s", host); close(s); return; }
    if (connect(s, (struct sockaddr *)&sa, sizeof(sa)) != 0) { logmsg(1, "直查 usbmuxd：connect %s:%d errno=%d", host, port, errno); close(s); return; }
    logmsg(0, "直查 usbmuxd：connect 成功（inet_pton 路径）");

    /* v0.2.7：库内部用的是 getaddrinfo 解析路径，这里照样测一遍，确认沙箱是否只放行其中一种 */
    {
        struct addrinfo hints, *res2 = NULL;
        memset(&hints, 0, sizeof(hints));
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        char portstr[16];
        snprintf(portstr, sizeof(portstr), "%d", port);
        int gai = getaddrinfo(host, portstr, &hints, &res2);
        if (gai != 0 || !res2) {
            logmsg(1, "getaddrinfo 测试：失败 gai=%d", gai);
        } else {
            int s2 = socket(res2->ai_family, res2->ai_socktype, res2->ai_protocol);
            int rc2 = -1, e2 = 0;
            if (s2 >= 0) {
                rc2 = connect(s2, res2->ai_addr, res2->ai_addrlen);
                e2 = errno;
                close(s2);
            } else {
                e2 = errno;
            }
            logmsg(0, "getaddrinfo 测试：family=%d rc=%d errno=%d", res2->ai_family, rc2, e2);
            freeaddrinfo(res2);
        }
    }

    const char *xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
        "<plist version=\"1.0\"><dict><key>MessageType</key><string>ListDevices</string>"
        "<key>ClientVersionString</key><string>Pallas</string><key>ProgName</key><string>Pallas</string>"
        "<key>kLibUSBMuxVersion</key><integer>3</integer></dict></plist>";
    uint32_t plen = (uint32_t)strlen(xml);
    char hdr[16];
    be32(plen + 16, hdr); be32(1, hdr + 4); be32(8, hdr + 8); be32(1, hdr + 12);
    if (send(s, hdr, 16, 0) != 16 || send(s, xml, plen, 0) != (ssize_t)plen) {
        logmsg(1, "直查 usbmuxd：发送失败 errno=%d", errno); close(s); return;
    }
    char lb[4]; size_t got = 0;
    while (got < 4) { ssize_t r = recv(s, lb + got, 4 - got, 0); if (r <= 0) break; got += (size_t)r; }
    if (got != 4) { logmsg(1, "直查 usbmuxd：读长度失败（假 usbmuxd 未回包）"); close(s); return; }
    uint32_t total = rd32(lb);
    if (total < 16 || total > (1u << 20)) { logmsg(1, "直查 usbmuxd：长度异常 %u", total); close(s); return; }
    char *buf = (char *)malloc(total + 1);
    if (!buf) { close(s); return; }
    size_t need = total - 4, off = 0;
    while (off < need) { ssize_t r = recv(s, buf + off, need - off, 0); if (r <= 0) break; off += (size_t)r; }
    buf[off] = 0;
    for (size_t i = 0; i < off; i++) {
        unsigned char c = (unsigned char)buf[i];
        if (c != '\n' && c != '\t' && (c < 0x20 || c > 0x7e)) buf[i] = ' ';
    }
    logmsg(0, "直查 usbmuxd：回包 %u 字节：%.700s", total, buf);
    free(buf); close(s);
}

/* ---- v0.2.8：自造网络 idevice，绕开 libusbmuxd 的设备列表解析 ----
 * 实测结论：我们的 ListDevices 回包是 XML，`<integer>` 被 libplist 解析成 PLIST_INT，
 * 而 device_info_from_plist() 只认 PLIST_UINT → handle 恒为 0 → usbmuxd_get_device()
 * 用 "handle > 0" 判断列表结束 → 整表被判空 → 返回 -ENODEV → idevice_new 的 -3。
 * 因此不再走设备列表：按库内 struct idevice_private 的 ABI 造设备对象，
 * 让它走 idevice_connect() 的 CONNECTION_NETWORK 分支直连隧道对端 lockdown 口。 */
struct pallas_idevice { char *udid; uint32_t mux_id; int conn_type; void *conn_data; int version; };

static idevice_t pallas_make_net_device(const char *udid, const char *ip) {
    struct pallas_idevice *d = (struct pallas_idevice *)calloc(1, sizeof(struct pallas_idevice));
    if (!d) return NULL;
    d->udid = strdup((udid && udid[0]) ? udid : "00008101-001630C63628001E");
    d->mux_id = 1;
    d->conn_type = 2;                     /* CONNECTION_NETWORK */
    d->version = 0;
    unsigned char *sa = (unsigned char *)calloc(1, 16);  /* 库只读前 16 字节 */
    if (!sa || !d->udid) { free(sa); free(d->udid); free(d); return NULL; }
    sa[0] = 16;                            /* sin_len */
    sa[1] = AF_INET;                       /* 库按 conn_data[1] == 0x02 判 AF_INET */
    struct in_addr a;
    if (inet_pton(AF_INET, ip, &a) != 1) { free(sa); free(d->udid); free(d); return NULL; }
    memcpy(sa + 4, &a, 4);                 /* 端口由 idevice_connect(dev, port) 填 */
    d->conn_data = sa;
    return (idevice_t)d;
}

static int open_device(const char *udid, idevice_t *dev, lockdownd_client_t *ld) {
    int err = -3;
    *dev = NULL; *ld = NULL;
    const char *envaddr = getenv("USBMUXD_SOCKET_ADDRESS");
    logmsg(0, "C 侧 USBMUXD_SOCKET_ADDRESS=%s", envaddr ? envaddr : "(空)");

    /* 首选：直连隧道对端 lockdown 口，完全不查设备列表 */
    const char *peer = getenv("PALLAS_PEER_IP");
    if (!peer || !peer[0]) peer = "10.7.0.1";
    for (int i = 0; i < 3; i++) {
        idevice_t d = pallas_make_net_device(udid, peer);
        if (!d) { logmsg(1, "自造网络设备失败（内存/地址解析）"); break; }
        err = lockdownd_client_new(d, ld, "Pallas");
        if (err == 0 && *ld) { *dev = d; logmsg(0, "已直连 %s:62078（第 %d 次）", peer, i + 1); break; }
        logmsg(1, "直连 lockdown 第 %d 次: %d", i + 1, err);
        idevice_free(d);
        usleep(500 * 1000);
    }

    /* 兜底：老的假 usbmuxd 路径（保留取证能力） */
    if (!*dev) {
        dump_mux_devices();
        for (int i = 0; i < 3; i++) {
            err = idevice_new_with_options(dev, udid, LOOKUP_USBmux_NETWORK);
            if (err == 0 && *dev) break;
            logmsg(1, "idevice_new(按UDID) 第 %d 次: %d", i + 1, err);
            usleep(300 * 1000);
        }
        if (err != 0 || !*dev) {
            for (int i = 0; i < 4; i++) {
                err = idevice_new_with_options(dev, NULL, LOOKUP_USBmux_NETWORK);
                if (err == 0 && *dev) { logmsg(0, "按 UDID 查不到，已改用列表首个设备建连（第 %d 次）", i + 1); break; }
                logmsg(1, "idevice_new(首个设备) 第 %d 次: %d", i + 1, err);
                usleep(300 * 1000);
            }
        }
        if (err != 0 || !*dev) {
            logmsg(1, "idevice_new 最终失败: %d（隧道/假usbmuxd未就位？）", err);
            dump_mux_devices();
            return -1;
        }
        err = lockdownd_client_new(*dev, ld, "Pallas");
    }
    if (err != 0 || !*ld) { logmsg(1, "lockdown 建连: %d", err); idevice_free(*dev); *dev = NULL; return -1; }

    /* StartSession：第 2 参是 HostID。优先用配对文件里的 HostID（与电脑侧一致），
     * 读不到再退回 Swift 传进来的 BUID 兜底，保证不会因为空指针直接失败。 */
    char *host_id = pallas_pairing_string("HostID");
    if (!host_id) {
        const char *env_host = getenv("PALLAS_HOST_ID");
        if (env_host && env_host[0]) host_id = strdup(env_host);
    }
    logmsg(0, "StartSession 使用 HostID=%s", host_id ? host_id : "(空)");
    char *session_id = NULL;
    int ssl = 0;
    logmsg(0, "调用 lockdownd_start_session（host_id=%s）", host_id ? host_id : "");
    err = lockdownd_start_session(*ld, host_id ? host_id : "", &session_id, &ssl);
    if (host_id) free(host_id);
    logmsg(0, "lockdownd_start_session 返回 %d (0x%08X)，ssl=%d", err, (unsigned)err, ssl);
    if (session_id) free(session_id);
    if (err != 0) {
        logmsg(1, "StartSession: %d（配对记录是否仍被本机信任？）", err);
        lockdownd_client_free(*ld); *ld = NULL;
        idevice_free(*dev); *dev = NULL;
        return -1;
    }
    logmsg(0, "StartSession 成功（跳过 ValidatePair，SSL=%d）", ssl);
    return 0;
}

int pallas_lockdown_value(const char *udid, const char *key, char **out) {
    *out = NULL;
    idevice_t dev = NULL; lockdownd_client_t ld = NULL;
    if (open_device(udid, &dev, &ld) != 0) return -1;
    plist_t val = NULL;
    int err = lockdownd_get_value(ld, NULL, key, &val);
    int rc = -1;
    if (err == 0 && val) {
        char *s = NULL;
        plist_get_string_val(val, &s);
        if (s) { *out = s; rc = 0; }
        plist_free(val);
    }
    lockdownd_client_free(ld); idevice_free(dev);
    return rc;
}

int pallas_probe(const char *udid, pallas_log_cb cb, void *ctx) {
    g_cb = cb;
    g_ctx = ctx;
    idevice_t dev = NULL; lockdownd_client_t ld = NULL;
    if (open_device(udid, &dev, &ld) != 0) return -1;
    lockdownd_service_descriptor_t svc = NULL;
    int err = lockdownd_start_service(ld, "com.apple.mobilebackup2", &svc);
    if (err != 0 || !svc) {
        logmsg(1, "启动 mobilebackup2: %d", err);
        lockdownd_client_free(ld); idevice_free(dev);
        return -1;
    }
    logmsg(0, "Started \"com.apple.mobilebackup2\"（与电脑版日志同款）");
    lockdownd_service_descriptor_free(svc);
    lockdownd_client_free(ld); idevice_free(dev);
    return 0;
}

/* 发送单个备份文件：be32(pathlen)+path → 分块 be32(len+1)+0x0C+data → be32(1)+0x00 */
static int send_file(mobilebackup2_client_t mb2, const char *dir, const char *rel, int *multi_err) {
    char hdr[5];
    uint32_t pathlen = (uint32_t)strlen(rel);
    be32(pathlen, hdr);
    if (send_all(mb2, hdr, 4) != 0) return -1;
    if (send_all(mb2, rel, pathlen) != 0) return -1;

    char path[2048];
    snprintf(path, sizeof(path), "%s/%s", dir, rel);
    FILE *f = fopen(path, "rb");
    if (!f) {
        const char *desc = strerror(errno);
        uint32_t n = (uint32_t)strlen(desc);
        be32(n + 1, hdr); hdr[4] = CODE_ERROR_LOCAL;
        send_all(mb2, hdr, 5);
        send_all(mb2, desc, n);
        logmsg(1, "缺文件: %s", rel);
        *multi_err = 1;
        return 0;
    }
    fseek(f, 0, SEEK_END); long total = ftell(f); fseek(f, 0, SEEK_SET);
    char buf[32768];
    long sent = 0;
    while (sent < total) {
        uint32_t chunk = (uint32_t)((total - sent) < (long)sizeof(buf) ? (total - sent) : (long)sizeof(buf));
        size_t r = fread(buf, 1, chunk, f);
        if (r == 0) break;
        be32((uint32_t)r + 1, hdr); hdr[4] = CODE_FILE_DATA;
        if (send_all(mb2, hdr, 5) != 0) { fclose(f); return -1; }
        if (send_all(mb2, buf, (uint32_t)r) != 0) { fclose(f); return -1; }
        sent += (long)r;
    }
    fclose(f);
    be32(1, hdr); hdr[4] = CODE_SUCCESS;
    if (send_all(mb2, hdr, 5) != 0) return -1;
    logmsg(0, "→ %s（%ld 字节）", rel, total);
    return 0;
}

static void handle_send_files(mobilebackup2_client_t mb2, plist_t message, const char *dir) {
    plist_t files = plist_array_get_item(message, 1);
    uint32_t cnt = files ? plist_array_get_size(files) : 0;
    int multi = 0;
    for (uint32_t i = 0; i < cnt; i++) {
        plist_t item = plist_array_get_item(files, i);
        char *rel = NULL;
        plist_get_string_val(item, &rel);
        if (!rel) continue;
        int rc = send_file(mb2, dir, rel, &multi);
        free(rel);
        if (rc != 0) break;
    }
    char zero[4] = {0, 0, 0, 0};
    send_all(mb2, zero, 4);
    plist_t empty = plist_new_dict();
    mobilebackup2_send_status_response(mb2, multi ? -13 : 0, multi ? "Multi status" : NULL, empty);
    plist_free(empty);
}

/* 接收设备上传的文件（Status.plist 等） */
static void handle_receive_files(mobilebackup2_client_t mb2, plist_t message, const char *dir) {
    char buf[32768];
    uint32_t r = 0, nlen = 0;
    char code = 0;
    for (;;) {
        if (mobilebackup2_receive_raw(mb2, buf, 4, &r) != 0 || r != 4) break;
        nlen = rd32(buf);
        if (nlen == 0) break;
        if (nlen > 4096) break;
        char *dname = malloc(nlen + 1);
        if (mobilebackup2_receive_raw(mb2, dname, nlen, &r) != 0) { free(dname); break; }
        dname[r] = 0;
        if (mobilebackup2_receive_raw(mb2, buf, 4, &r) != 0 || r != 4) { free(dname); break; }
        nlen = rd32(buf);
        if (nlen == 0 || nlen > 4096) { free(dname); break; }
        char *fname = malloc(nlen + 1);
        if (mobilebackup2_receive_raw(mb2, fname, nlen, &r) != 0) { free(dname); free(fname); break; }
        fname[r] = 0;

        char path[2048];
        snprintf(path, sizeof(path), "%s/%s", dir, fname);
        FILE *f = fopen(path, "wb");
        for (;;) {
            if (mobilebackup2_receive_raw(mb2, buf, 4, &r) != 0 || r != 4) break;
            nlen = rd32(buf);
            if (nlen == 0) break;
            if (mobilebackup2_receive_raw(mb2, &code, 1, &r) != 0 || r != 1) break;
            if (code == CODE_FILE_DATA && f) {
                uint32_t left = nlen - 1;
                while (left > 0) {
                    uint32_t want = left < sizeof(buf) ? left : (uint32_t)sizeof(buf);
                    if (mobilebackup2_receive_raw(mb2, buf, want, &r) != 0 || r == 0) break;
                    fwrite(buf, 1, r, f);
                    left -= r;
                }
            } else if (code == CODE_ERROR_REMOTE) {
                uint32_t left = nlen - 1;
                while (left > 0) {
                    uint32_t want = left < sizeof(buf) ? left : (uint32_t)sizeof(buf);
                    if (mobilebackup2_receive_raw(mb2, buf, want, &r) != 0 || r == 0) break;
                    left -= r;
                }
            } else break;
        }
        if (f) fclose(f);
        logmsg(0, "← %s", fname);
        free(dname); free(fname);
        if (nlen == 0) break;
    }
    plist_t empty = plist_new_dict();
    mobilebackup2_send_status_response(mb2, 0, NULL, empty);
    plist_free(empty);
}

static void mkdirs(const char *path) {
    char tmp[2048];
    snprintf(tmp, sizeof(tmp), "%s", path);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') { *p = 0; mkdir(tmp, 0755); *p = '/'; }
    }
    mkdir(tmp, 0755);
}

static void status_ok(mobilebackup2_client_t mb2) {
    plist_t empty = plist_new_dict();
    mobilebackup2_send_status_response(mb2, 0, NULL, empty);
    plist_free(empty);
}

int pallas_restore(const char *backup_dir, const char *udid, int reboot, pallas_log_cb cb, void *ctx) {
    g_cb = cb;
    g_ctx = ctx;
    idevice_t dev = NULL; lockdownd_client_t ld = NULL;
    if (open_device(udid, &dev, &ld) != 0) return -1;

    /* AFC 同步锁（best-effort，与电脑版一致） */
    lockdownd_service_descriptor_t afcsvc = NULL;
    if (lockdownd_start_service(ld, "com.apple.afc", &afcsvc) == 0 && afcsvc) {
        afc_client_t afc = NULL;
        if (afc_client_new(dev, afcsvc, &afc) == 0 && afc) {
            uint64_t handle = 0;
            if (afc_file_open(afc, "/com.apple.itunes.lock_sync", 2, &handle) == 0 && handle) {
                afc_file_lock(afc, handle, 2);
                afc_file_close(afc, handle);
            }
            afc_client_free(afc);
        }
        lockdownd_service_descriptor_free(afcsvc);
    }

    lockdownd_service_descriptor_t svc = NULL;
    int err = lockdownd_start_service(ld, "com.apple.mobilebackup2", &svc);
    if (err != 0 || !svc) {
        logmsg(1, "启动 mobilebackup2: %d", err);
        lockdownd_client_free(ld); idevice_free(dev);
        return -1;
    }
    mobilebackup2_client_t mb2 = NULL;
    err = mobilebackup2_client_new(dev, svc, &mb2);
    lockdownd_service_descriptor_free(svc);
    if (err != 0 || !mb2) {
        logmsg(1, "mobilebackup2_client_new: %d", err);
        lockdownd_client_free(ld); idevice_free(dev);
        return -1;
    }

    double versions[2] = {2.0, 2.1};
    double remote = 0;
    err = mobilebackup2_version_exchange(mb2, versions, 2, &remote);
    if (err != 0) {
        logmsg(1, "版本交换: %d", err);
        mobilebackup2_client_free(mb2); lockdownd_client_free(ld); idevice_free(dev);
        return -1;
    }
    logmsg(0, "协议版本 %.1f", remote);

    plist_t opts = plist_new_dict();
    plist_dict_set_item(opts, "RestoreSystemFiles", plist_new_bool(1));
    plist_dict_set_item(opts, "RestoreShouldReboot", plist_new_bool(reboot ? 1 : 0));
    plist_dict_set_item(opts, "RestoreDontCopyBackup", plist_new_bool(1));
    plist_dict_set_item(opts, "RestorePreserveSettings", plist_new_bool(1));
    plist_dict_set_item(opts, "RemoveItemsNotRestored", plist_new_bool(0));
    err = mobilebackup2_send_request(mb2, "Restore", udid, udid, opts);
    plist_free(opts);
    if (err != 0) {
        logmsg(1, "Restore 请求被拒: %d", err);
        mobilebackup2_client_free(mb2); lockdownd_client_free(ld); idevice_free(dev);
        return -1;
    }
    logmsg(0, "Restore 请求已受理，进入文件对话…");

    int operation_ok = 0;
    int result_code = -1;
    int timeouts = 0;
    for (;;) {
        plist_t message = NULL;
        char *dlmsg = NULL;
        err = mobilebackup2_receive_message(mb2, &message, &dlmsg);
        if (err == -4 /* MOBILEBACKUP2_E_RECEIVE_TIMEOUT */) {
            if (++timeouts > 60) { logmsg(1, "设备长时间无响应"); break; }
            continue;
        }
        if (err != 0) { logmsg(1, "receive_message: %d", err); break; }
        timeouts = 0;
        if (!dlmsg) { if (message) plist_free(message); break; }

        if (!strcmp(dlmsg, "DLMessageDownloadFiles")) {
            handle_send_files(mb2, message, backup_dir);
        } else if (!strcmp(dlmsg, "DLMessageUploadFiles")) {
            handle_receive_files(mb2, message, backup_dir);
        } else if (!strcmp(dlmsg, "DLMessageGetFreeDiskSpace")) {
            struct statvfs fs;
            uint64_t freeb = 0;
            if (statvfs(backup_dir, &fs) == 0) freeb = (uint64_t)fs.f_bavail * fs.f_frsize;
            plist_t n = plist_new_uint(freeb);
            mobilebackup2_send_status_response(mb2, 0, NULL, n);
            plist_free(n);
        } else if (!strcmp(dlmsg, "DLMessageCreateDirectory")) {
            char *p = NULL;
            plist_get_string_val(plist_array_get_item(message, 1), &p);
            if (p) {
                char full[2048];
                snprintf(full, sizeof(full), "%s/%s", backup_dir, p);
                mkdirs(full);
                free(p);
            }
            status_ok(mb2);
        } else if (!strcmp(dlmsg, "DLMessageMoveFiles") || !strcmp(dlmsg, "DLMessageMoveItems")) {
            plist_t moves = plist_array_get_item(message, 1);
            plist_dict_iter it = NULL;
            plist_dict_new_iter(moves, &it);
            char *key = NULL; plist_t val = NULL;
            if (it) {
                do {
                    plist_dict_next_item(moves, it, &key, &val);
                    if (key && val) {
                        char *dst = NULL;
                        plist_get_string_val(val, &dst);
                        if (dst) {
                            char oldp[2048], newp[2048];
                            snprintf(oldp, sizeof(oldp), "%s/%s", backup_dir, key);
                            snprintf(newp, sizeof(newp), "%s/%s", backup_dir, dst);
                            rename(oldp, newp);
                            free(dst);
                        }
                    }
                    free(key); key = NULL;
                } while (val);
                free(it);
            }
            status_ok(mb2);
        } else if (!strcmp(dlmsg, "DLMessageRemoveFiles") || !strcmp(dlmsg, "DLMessageRemoveItems")) {
            plist_t removes = plist_array_get_item(message, 1);
            uint32_t cnt = removes ? plist_array_get_size(removes) : 0;
            for (uint32_t i = 0; i < cnt; i++) {
                char *p = NULL;
                plist_get_string_val(plist_array_get_item(removes, i), &p);
                if (p) {
                    char full[2048];
                    snprintf(full, sizeof(full), "%s/%s", backup_dir, p);
                    remove(full);
                    free(p);
                }
            }
            status_ok(mb2);
        } else if (!strcmp(dlmsg, "DLMessageDisconnect")) {
            free(dlmsg); if (message) plist_free(message);
            break;
        } else if (!strcmp(dlmsg, "DLMessageProcessMessage")) {
            plist_t dict = plist_array_get_item(message, 1);
            plist_t ec = plist_dict_get_item(dict, "ErrorCode");
            uint64_t code = 0;
            if (ec) plist_get_uint_val(ec, &code);
            if (code == 0) { operation_ok = 1; result_code = 0; }
            else {
                result_code = -(int)code;
                char *desc = NULL;
                plist_get_string_val(plist_dict_get_item(dict, "ErrorDescription"), &desc);
                logmsg(1, "设备返回 ErrorCode %llu: %s", (unsigned long long)code, desc ? desc : "(未知)");
                free(desc);
            }
            free(dlmsg); if (message) plist_free(message);
            break;
        } else {
            logmsg(0, "未处理消息 %s（回 -1）", dlmsg);
            plist_t empty = plist_new_dict();
            mobilebackup2_send_status_response(mb2, -1, "Operation not supported", empty);
            plist_free(empty);
        }
        free(dlmsg);
        if (message) plist_free(message);
    }

    mobilebackup2_client_free(mb2);
    lockdownd_client_free(ld);
    idevice_free(dev);
    if (operation_ok) {
        logmsg(0, reboot ? "Restore Successful，设备将自动重启" : "Restore Successful");
        return 0;
    }
    logmsg(1, "Restore Failed（%d）", result_code);
    return result_code ? result_code : -1;
}

int pallas_enable_debug(void) {
    idevice_set_debug_level(1);
    return 1;
}