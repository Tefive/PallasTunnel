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
#include <sys/un.h>
#include <netinet/in.h>
#include <netdb.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <pthread.h>

typedef struct idevice_int *idevice_t;
typedef struct lockdownd_client_int *lockdownd_client_t;
typedef struct lockdownd_service_descriptor_int *lockdownd_service_descriptor_t;
typedef struct mobilebackup2_client_int *mobilebackup2_client_t;
typedef struct afc_client_int *afc_client_t;
typedef struct plist_st *plist_t;

/* pallas_userpref.c：从 App 内的配对文件读字符串字段（返回 malloc 副本） */
char *pallas_pairing_string(const char *key);

/* idevice */
int idevice_new_with_options(idevice_t *device, const char *udid, int options);
void idevice_free(idevice_t device);
void idevice_set_debug_level(int level);
/* 注意：usbmuxd_set_debug_level 该二进制包不导出（build19/20 两次链接实测），
 * weak_import 亦不被链接器放行 → 一律不引用，只用 idevice 级调试。 */

/* v0.3.1：lockdown 改由 pallas_session.c 用 property_list_service 自建。
 * 库里那套 lockdownd_*（尤其 start_session）在这个包上会提前返回并在 free 时 abort，
 * 真机 .ips 已证实（libmalloc: pointer being freed was not allocated）。 */
int pallas_ld_open(idevice_t dev, void **sess);
int pallas_ld_start_service(void *sess, const char *name, pallas_svc_t *out);
int pallas_ld_get_string(void *sess, const char *key, char **out);
void pallas_ld_close(void *sess);
int pallas_svc_tls_probe(void *device, pallas_svc_t *svc);
int pallas_svc_proto_probe(void *device, pallas_svc_t *svc, int mode);

/* v0.3.14：心跳。iOS 对「走网络连进来的主机」会定期 Ping，host 不回 Pong 就直接掐线，
 * 症状正是「服务刚开就被 reset」。—— SideStore 文档里把它叫 InvalidVPN。 */
int heartbeat_client_new(void *device, void *service, void **client);
int heartbeat_send(void *client, plist_t plist);
int heartbeat_receive_with_timeout(void *client, plist_t *plist, uint32_t timeout_ms);
plist_t plist_new_dict(void);
plist_t plist_new_string(const char *val);
plist_t plist_dict_get_item(plist_t dict, const char *key);
void plist_dict_set_item(plist_t dict, const char *key, plist_t val);
void plist_get_string_val(plist_t node, char **val);

/* mobilebackup2 */
int mobilebackup2_client_new(idevice_t device, void *service, mobilebackup2_client_t *client);
void mobilebackup2_client_free(mobilebackup2_client_t client);
int mobilebackup2_version_exchange(mobilebackup2_client_t client, double local_versions[], char count, double *remote_version);
int mobilebackup2_send_request(mobilebackup2_client_t client, const char *request, const char *target_identifier, const char *source_identifier, plist_t options);
int mobilebackup2_receive_message(mobilebackup2_client_t client, plist_t *message, char **dlmessage);
int mobilebackup2_send_raw(mobilebackup2_client_t client, const char *data, uint32_t length, uint32_t *bytes);
int mobilebackup2_receive_raw(mobilebackup2_client_t client, char *data, uint32_t length, uint32_t *bytes);
int mobilebackup2_send_status_response(mobilebackup2_client_t client, int status_code, const char *status_message, plist_t status_dict);

/* afc（仅同步锁，best-effort） */
int afc_client_new(idevice_t device, void *service, afc_client_t *client);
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

/* v0.3.3：idevice_free 在本工程实际链到 minimuxer 的 Rust 实现（idevice_ffi），
 * 对手工构造的 struct idevice_private 调用它会在 core::ptr::drop_glue 里
 * 解引用非法 Box → SIGSEGV（真机 23:04:03 崩溃栈证实）。
 * 所以设备一律不释放：进程寿命很短，泄漏这点内存无害。 */
static void release_dev(idevice_t d) { (void)d; }

/* ---- v0.3.8：改走设备自带的 usbmuxd（/var/run/usbmuxd）----
 * USB 实测（2026-12-07）：mobilebackup2 走 usbmuxd 时设备立刻发 DLMessageVersionExchange。
 * 直连服务端口（Wi-Fi 或隧道）一律在 TLS 之后被设备关掉，AFC 也一样。
 * 所以手机端唯一可用的中继就是设备自己的 usbmuxd：我们自己发 ListDevices 拿本机
 * DeviceID（不经过库，避开 PLIST_INT 解析坑），再按 CONNECTION_USBMUXD 造设备，
 * 让 idevice_connect() → usbmuxd_connect(handle, port) 由它转给本地服务。 */

static int read_exact(int s, void *buf, size_t n) {
    size_t off = 0;
    while (off < n) {
        ssize_t r = recv(s, (char *)buf + off, n - off, 0);
        if (r <= 0) return -1;
        off += (size_t)r;
    }
    return 0;
}

/* v0.3.9：设备内 usbmuxd 的可能入口——unix socket 与 27015 TCP 都试。
 * 隧道那头 10.7.0.1 就是设备本机，127.0.0.1 会被沙盒 EPERM。 */
static int mux_connect(const char *target) {
    int s = -1;
    if (!strncmp(target, "unix:", 5)) {
        s = socket(AF_UNIX, SOCK_STREAM, 0);
        if (s < 0) return -1;
        struct sockaddr_un un;
        memset(&un, 0, sizeof(un));
        un.sun_family = AF_UNIX;
        strncpy(un.sun_path, target + 5, sizeof(un.sun_path) - 1);
        if (connect(s, (struct sockaddr *)&un, sizeof(un)) != 0) {
            int e = errno; close(s); errno = e; return -1;
        }
    } else {
        const char *hp = target + 4;
        const char *colon = strrchr(hp, ':');
        if (!colon) return -1;
        char host[64];
        size_t hl = (size_t)(colon - hp);
        if (hl >= sizeof(host)) return -1;
        memcpy(host, hp, hl); host[hl] = 0;
        s = socket(AF_INET, SOCK_STREAM, 0);
        if (s < 0) return -1;
        struct sockaddr_in sa;
        memset(&sa, 0, sizeof(sa));
        sa.sin_family = AF_INET;
        sa.sin_port = htons((unsigned short)atoi(colon + 1));
        if (inet_pton(AF_INET, host, &sa.sin_addr) != 1) { close(s); return -1; }
        if (connect(s, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
            int e = errno; close(s); errno = e; return -1;
        }
    }
    struct timeval tv = {2, 0};
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    return s;
}

static int pallas_usbmux_handle(const char *target) {
    int s = mux_connect(target);
    if (s < 0) {
        logmsg(1, "中继 %s 连不上 errno=%d", target, errno);
        return -1;
    }
    const char *body =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
        "<plist version=\"1.0\"><dict>"
        "<key>MessageType</key><string>ListDevices</string>"
        "<key>ProgName</key><string>Pallas</string>"
        "<key>ClientVersionString</key><string>Pallas</string>"
        "</dict></plist>";
    uint32_t blen = (uint32_t)strlen(body), total = blen + 16;
    unsigned char hdr[16];
    uint32_t ver = 1, type = 8, tag = 1;
    memcpy(hdr, &total, 4); memcpy(hdr + 4, &ver, 4);
    memcpy(hdr + 8, &type, 4); memcpy(hdr + 12, &tag, 4);
    if (send(s, hdr, 16, 0) != 16 || send(s, body, blen, 0) != (ssize_t)blen) {
        logmsg(1, "usbmuxd 发 ListDevices 失败 errno=%d", errno);
        close(s);
        return -1;
    }
    unsigned char rh[16];
    if (read_exact(s, rh, 4) != 0) { close(s); return -1; }
    uint32_t rlen;
    memcpy(&rlen, rh, 4);
    if (rlen < 16 || rlen > (1u << 20)) { close(s); return -1; }
    if (read_exact(s, rh + 4, 12) != 0) { close(s); return -1; }
    unsigned char *buf = (unsigned char *)calloc(1, rlen - 16 + 1);
    if (!buf) { close(s); return -1; }
    if (read_exact(s, buf, rlen - 16) != 0) { free(buf); close(s); return -1; }
    close(s);

    /* 从回包里抠 DeviceID：<key>DeviceID</key> 后面紧跟 <integer>N</integer> */
    int handle = -1;
    char *p = strstr((char *)buf, "<key>DeviceID</key>");
    if (p) {
        p = strstr(p, "<integer>");
        if (p) handle = atoi(p + 9);
    }
    logmsg(handle >= 0 ? 0 : 1, "中继 %s → DeviceID=%d（回包 %u 字节）", target, handle, rlen);
    free(buf);
    return handle;
}

static idevice_t pallas_make_mux_device(const char *udid, uint32_t handle) {
    struct pallas_idevice *d = (struct pallas_idevice *)calloc(1, sizeof(struct pallas_idevice));
    if (!d) return NULL;
    d->udid = strdup((udid && udid[0]) ? udid : "00008101-001630C63628001E");
    if (!d->udid) { free(d); return NULL; }
    d->mux_id = handle;
    d->conn_type = 1;                      /* CONNECTION_USBMUXD */
    d->conn_data = NULL;
    d->version = 0;
    return (idevice_t)d;
}

/* v0.3.4：服务端口连通性自查（只连不发，立刻关）。
 * 真机 23:12 的现场：StartService 拿到 afc/backup2 端口后 client_new 直接 MuxError，
 * 到底是端口连不上还是别的原因，靠这一行 errno 分开。 */
static int tcp_probe(const char *ip, unsigned short port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return errno;
    struct timeval tv = {2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons(port);
    if (inet_pton(AF_INET, ip, &sa.sin_addr) != 1) { close(fd); return EINVAL; }
    int rc = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
    int e = (rc == 0) ? 0 : errno;
    close(fd);
    return e;
}

static const char *peer_ip(void) {
    const char *p = getenv("PALLAS_PEER_IP");
    return (p && p[0]) ? p : "10.7.0.1";
}

/* ---- v0.3.11：服务端口的正确地址是「设备自己的 Wi-Fi IPv4」----
 * v0.3.10 把服务连到 127.0.0.1，结果设备当场 RST（回环上那层 socket 只认外来主机）。
 * 电脑侧实测（pymobiledevice3 mobdev2 走 mDNS）：不插线，直连 192.168.1.31 上的
 * backup2 端口，设备立刻回 DLMessageVersionExchange。说明服务端口监听在 Wi-Fi 地址上。
 * 所以手机端也照这个来：优先本机 Wi-Fi IPv4（Swift 传 PALLAS_SVC_IP），
 * 其次 127.0.0.1，最后才是隧道对端（留取证）。 */
static const char *svc_ip(void) {
    const char *p = getenv("PALLAS_SVC_IP");
    return (p && p[0]) ? p : NULL;
}

static idevice_t service_dev_for(idevice_t dev, const char *udid, const char *host) {
    if (!dev) return dev;
    struct pallas_idevice *d = (struct pallas_idevice *)dev;
    if (d->conn_type != 2) return dev;      /* 真 usbmuxd 中继：原样用，别动 */
    idevice_t s = pallas_make_net_device(udid, host);
    return s ? s : dev;
}

/* ---- v0.3.14：心跳 ----
 * iOS 把「走网络连进来的主机」当 Wi-Fi 同步主机看，会定期发 {Command: Ping}，
 * 主机得回 {Command: Pong}。不回的话，新开的服务会被当场掐断——
 * 这正是我们看到的「TLS 握手成功 → 1ms 内 RST」。
 * 起一个独立线程常驻收包，收到 Ping 就回 Pong。 */
static void *pallas_hb_loop(void *arg) {
    void *hb = arg;
    int pings = 0, fails = 0;
    for (int i = 0; i < 20000; i++) {
        plist_t p = NULL;
        if (heartbeat_receive_with_timeout(hb, &p, 3000) != 0) {
            /* 设备平时不发东西，3 秒空转很正常，别当断线；连续失败才收手 */
            if (++fails < 6) continue;
            logmsg(1, "心跳断了（已回 %d 次）", pings);
            break;
        }
        fails = 0;
        char *cmd = NULL;
        plist_t node = plist_dict_get_item(p, "Command");
        if (node) plist_get_string_val(node, &cmd);
        /* 设备先喊 Marco，主机必须回 Polo，否则它把会话连同服务一起掐掉；
         * 之后是周期性的 Ping → Pong。 */
        const char *reply = NULL;
        if (cmd && strcmp(cmd, "Marco") == 0) reply = "Polo";
        else if (cmd && strcmp(cmd, "Ping") == 0) reply = "Pong";
        if (reply) {
            plist_t r = plist_new_dict();
            plist_dict_set_item(r, "Command", plist_new_string(reply));
            int e = heartbeat_send(hb, r);
            plist_free(r);
            pings++;
            if (e != 0) logmsg(1, "回 %s 失败: %d", reply, e);
            else if (pings <= 5) logmsg(0, "心跳 %s → %s（第 %d 次）", cmd, reply, pings);
        } else {
            char *v = NULL;
            plist_t iv = plist_dict_get_item(p, "Interval");
            if (iv) plist_get_string_val(iv, &v);
            logmsg(0, "心跳收到未知指令: %s", cmd ? cmd : "(无 Command)");
            free(v);
        }
        free(cmd);
        plist_free(p);
    }
    return NULL;
}

static int pallas_hb_start(idevice_t dev, const char *udid, void *sess) {
    pallas_svc_t s;
    if (pallas_ld_start_service(sess, "com.apple.mobile.heartbeat", &s) != 0) {
        logmsg(1, "心跳服务启动失败（iOS 没给端口）");
        return -1;
    }
    unsigned short port = s.port;
    idevice_t hd = service_dev_for(dev, udid, peer_ip());
    void *hb = NULL;
    int e = heartbeat_client_new(hd, &s, &hb);
    free(s.identifier);
    if (e != 0 || !hb) {
        logmsg(1, "心跳建连失败: %d（端口 %u）", e, port);
        return -1;
    }
    logmsg(0, "心跳已启动：端口 %u，走 %s", port, peer_ip());
    pthread_t th;
    if (pthread_create(&th, NULL, pallas_hb_loop, hb) == 0) pthread_detach(th);
    else logmsg(1, "心跳线程创建失败");
    return 0;
}

static int open_device(const char *udid, idevice_t *dev, void **sess) {
    int err = -3;
    *dev = NULL; *sess = NULL;
    const char *envaddr = getenv("USBMUXD_SOCKET_ADDRESS");
    logmsg(0, "C 侧 USBMUXD_SOCKET_ADDRESS=%s", envaddr ? envaddr : "(空)");

    /* v0.3.8/0.3.9：走设备自带的 usbmuxd（唯一能拿到服务的中继）。
     * USB 实测：mobilebackup2 经 usbmuxd 立刻发 VersionExchange；直连服务端口必被关。
     * 设备内入口依次试：unix socket → 隧道对端 27015 → 本机回环 27015。 */
    static const char *targets[] = {"unix:/var/run/usbmuxd", "tcp:10.7.0.1:27015", "tcp:127.0.0.1:27015", NULL};
    for (int ti = 0; targets[ti]; ti++) {
        int h = pallas_usbmux_handle(targets[ti]);
        if (h < 0) continue;
        const char *spec = targets[ti] + (targets[ti][0] == 'u' ? 5 : 4);
        setenv("USBMUXD_SOCKET_ADDRESS", spec, 1);
        idevice_t d = pallas_make_mux_device(udid, (uint32_t)h);
        if (d && pallas_ld_open(d, sess) == 0 && *sess) {
            *dev = d;
            logmsg(0, "已通过中继 %s 建好 lockdown 会话", spec);
            return 0;
        }
        logmsg(1, "中继 %s 会话建立失败，换下一个入口", spec);
        if (d) release_dev(d);
        *sess = NULL;
    }
    logmsg(1, "所有 usbmuxd 入口都不可用，回落直连模式");

    /* 首选：直连隧道对端 lockdown 口，完全不查设备列表 */
    const char *peer = getenv("PALLAS_PEER_IP");
    if (!peer || !peer[0]) peer = "10.7.0.1";
    for (int i = 0; i < 3; i++) {
        idevice_t d = pallas_make_net_device(udid, peer);
        if (!d) { logmsg(1, "自造网络设备失败（内存/地址解析）"); break; }
        if (pallas_ld_open(d, sess) == 0 && *sess) {
            *dev = d;
            logmsg(0, "已直连 %s:62078 并建好会话（第 %d 次）", peer, i + 1);
            return 0;
        }
        logmsg(1, "直连会话 第 %d 次失败", i + 1);
        release_dev(d);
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
        if (pallas_ld_open(*dev, sess) != 0) {
            logmsg(1, "lockdown 会话建立失败");
            *dev = NULL;
            return -1;
        }
    }
    return 0;
}

int pallas_lockdown_value(const char *udid, const char *key, char **out) {
    *out = NULL;
    idevice_t dev = NULL; void *sess = NULL;
    if (open_device(udid, &dev, &sess) != 0) return -1;
    int rc = pallas_ld_get_string(sess, key, out);
    pallas_ld_close(sess); release_dev(dev);
    return rc;
}

int pallas_probe(const char *udid, pallas_log_cb cb, void *ctx) {
    g_cb = cb;
    g_ctx = ctx;
    idevice_t dev = NULL; void *sess = NULL;
    if (open_device(udid, &dev, &sess) != 0) return -1;
    pallas_svc_t svc;
    if (pallas_ld_start_service(sess, "com.apple.mobilebackup2", &svc) != 0) {
        logmsg(1, "启动 mobilebackup2 失败");
        pallas_ld_close(sess); release_dev(dev);
        return -1;
    }
    logmsg(0, "Started \"com.apple.mobilebackup2\"：端口 %u（SSL=%d）", svc.port, (int)svc.ssl_enabled);
    /* v0.3.14：先把心跳开起来，再谈服务。
     * 10.7.0.1 与回环这两条路都是在 TLS 握手成功后 1ms 被 RST，形态完全一致；
     * iOS 对「走网络连进来的主机」会定期 Ping，不回 Pong 就把新开的服务掐掉。 */
    pallas_hb_start(dev, udid, sess);
    /* v0.3.11：自查按 ③ 的真实顺序来（本机 Wi-Fi IP → 回环） */
    const char *hosts2[2] = { svc_ip(), "127.0.0.1" };
    for (int i = 0; i < 2; i++) {
        if (!hosts2[i]) continue;
        int pe = tcp_probe(hosts2[i], svc.port);
        logmsg(pe == 0 ? 0 : 1, "服务端口自查 %s:%u → %s", hosts2[i], svc.port,
               pe == 0 ? "可连" : strerror(pe));
    }
    free(svc.identifier);

    /* v0.3.14：心跳开着的情况下，两条路都试——隧道（来源变成 10.7.1.1）优先，回环兜底。 */
    static const char *svc_list[] = {
        "com.apple.afc",
        "com.apple.mobile.installation_proxy",
        NULL
    };
    const char *hosts3[2] = { peer_ip(), "127.0.0.1" };
    for (int si = 0; svc_list[si]; si++) {
        for (int hi = 0; hi < 2; hi++) {
            pallas_svc_t s2;
            if (pallas_ld_start_service(sess, svc_list[si], &s2) != 0) {
                logmsg(1, "分级探测 %s 启动失败", svc_list[si]);
                break;
            }
            idevice_t sd = service_dev_for(dev, udid, hosts3[hi]);
            int rc = pallas_svc_proto_probe(sd, &s2, 0);
            logmsg(rc == 0 ? 0 : 1, "分级探测 %s @ %s:%u → %s", svc_list[si], hosts3[hi], s2.port,
                   rc == 0 ? "拿到数据，服务可用" : "拿不到数据");
            free(s2.identifier);
        }
    }
    /* backup2：被动等首包 / 主动发版本交换，各开一次新服务 */
    for (int round = 0; round < 2; round++) {
        pallas_svc_t s2;
        if (pallas_ld_start_service(sess, "com.apple.mobilebackup2", &s2) != 0) {
            logmsg(1, "分级探测 backup2 启动失败");
            break;
        }
        idevice_t sd = service_dev_for(dev, udid, peer_ip());
        logmsg(0, "分级探测 backup2 @ %s:%u %s", peer_ip(), s2.port,
               round == 0 ? "（被动等首包）" : "（主动发版本交换）");
        int rc = pallas_svc_proto_probe(sd, &s2, round);
        logmsg(rc == 0 ? 0 : 1, "分级探测 backup2 → %s", rc == 0 ? "收到设备回话" : "没收到");
        free(s2.identifier);
    }

    pallas_ld_close(sess); release_dev(dev);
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
    /* v0.3.16：设备来要文件时带的是 <UDID>/ 前缀（DLMessageDownloadFiles 实测
     * "00008101-001630C63628001E/Status.plist"），而备份目录里只有 Status.plist。
     * 直接按 rel 找会 fopen 失败 → 回 CODE_ERROR_LOCAL → 设备报 MBErrorDomain/204。
     * 所以找不到时去掉第一段目录名再试一次；发给设备的路径仍用 rel 原样。 */
    if (!f) {
        const char *slash = strchr(rel, '/');
        if (slash && slash[1]) {
            snprintf(path, sizeof(path), "%s/%s", dir, slash + 1);
            f = fopen(path, "rb");
        }
    }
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
    /* v0.3.18：把设备到底来要了哪些文件打出来（行数为 0 的话这里一次都不会出现） */
    logmsg(0, "DownloadFiles：设备要 %u 个文件", cnt);
    for (uint32_t i = 0; i < cnt; i++) {
        plist_t item = plist_array_get_item(files, i);
        char *rel = NULL;
        plist_get_string_val(item, &rel);
        if (!rel) continue;
        logmsg(0, "  要 %s", rel);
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

int pallas_restore(const char *backup_dir, const char *udid, int reboot, int system, pallas_log_cb cb, void *ctx) {
    g_cb = cb;
    g_ctx = ctx;
    idevice_t dev = NULL; void *sess = NULL;
    if (open_device(udid, &dev, &sess) != 0) return -1;

    /* v0.3.5：去掉 AFC 同步锁那一步（电脑版用来挡 iTunes 并发同步）。
     * 真机 23:46 崩溃：afc_client_new 内部 libmalloc "pointer being freed was not
     * allocated" → abort，直接打断 ③。这一步纯属保险，不是恢复必需，
     * 而且本机没有 iTunes 并发同步的场景，删掉最稳。 */

    /* v0.3.6：证据（真机 00:14:58）——我们先 tcp_probe 到 63990「可连」，
     * 紧接着库自己连同一个端口得到 Connection refused。
     * 说明设备上的服务监听是「一次性」的：先被我们那次探测握手吃掉就没了。
     * 所以 ③ 里不再预连端口，改成：每次重新 StartService 拿新端口 → 等 120ms → 直接交给库连。
     */
    mobilebackup2_client_t mb2 = NULL;
    int err = -1;
    /* v0.3.14：进 ③ 先把心跳开起来（② 那次会话已关，心跳得在本会话里重开） */
    pallas_hb_start(dev, udid, sess);
    /* v0.3.10：前 3 次连回环（服务端口真实监听地址），后 2 次回落到隧道地址，
     * 万一是别的情况还能留一次旧路径的取证。 */
    for (int att = 0; att < 5 && !mb2; att++) {
        /* v0.3.14 顺序：隧道优先（来源地址会变成 10.7.1.1，设备才当它是外来主机）→ 回环兜底 */
        const char *host;
        if (att < 3) host = peer_ip();
        else host = "127.0.0.1";
        pallas_svc_t svc;
        err = pallas_ld_start_service(sess, "com.apple.mobilebackup2", &svc);
        if (err != 0) {
            logmsg(1, "启动 mobilebackup2 失败: %d（第 %d 次）", err, att + 1);
            usleep(400 * 1000);
            continue;
        }
        logmsg(0, "Started \"com.apple.mobilebackup2\"：端口 %u（SSL=%d，第 %d 次），服务走 %s",
               svc.port, (int)svc.ssl_enabled, att + 1, host);
        usleep(120 * 1000);
        idevice_t sdev = service_dev_for(dev, udid, host);
        err = mobilebackup2_client_new(sdev, &svc, &mb2);
        free(svc.identifier);
        if (err == 0 && mb2) break;
        logmsg(1, "mobilebackup2_client_new 第 %d 次: %d（服务地址 %s）", att + 1, err, host);
        mb2 = NULL;
        usleep(500 * 1000);
    }
    if (err != 0 || !mb2) {
        logmsg(1, "mobilebackup2_client_new: %d", err);
        pallas_ld_close(sess); release_dev(dev);
        return -1;
    }

    double versions[2] = {2.0, 2.1};
    double remote = 0;
    err = mobilebackup2_version_exchange(mb2, versions, 2, &remote);
    if (err != 0) {
        logmsg(1, "版本交换: %d", err);
        mobilebackup2_client_free(mb2); pallas_ld_close(sess); release_dev(dev);
        return -1;
    }
    logmsg(0, "协议版本 %.1f", remote);

    plist_t opts = plist_new_dict();
    plist_dict_set_item(opts, "RestoreSystemFiles", plist_new_bool(system ? 1 : 0));
    plist_dict_set_item(opts, "RestoreShouldReboot", plist_new_bool(reboot ? 1 : 0));
    plist_dict_set_item(opts, "RestoreDontCopyBackup", plist_new_bool(1));
    /* v0.3.25：这里必须是 0。传 1 时设备走"保留现有设置"分支，清单里的文件一个都不恢复
       （电脑端实测日志 Starting to restore 0 files），症状就是"恢复成功但设备没变化"。
       备份里只带监管配置和向导标记两个文件，置 0 也只让这两个落地，不会刷回其它偏好。 */
    plist_dict_set_item(opts, "RestorePreserveSettings", plist_new_bool(0));
    plist_dict_set_item(opts, "RemoveItemsNotRestored", plist_new_bool(0));
    err = mobilebackup2_send_request(mb2, "Restore", udid, udid, opts);
    plist_free(opts);
    if (err != 0) {
        logmsg(1, "Restore 请求被拒: %d", err);
        mobilebackup2_client_free(mb2); pallas_ld_close(sess); release_dev(dev);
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
    pallas_ld_close(sess);
    release_dev(dev);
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


