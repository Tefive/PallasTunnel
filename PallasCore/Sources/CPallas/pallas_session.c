/* Pallas 自建 lockdown 会话（v0.3.1）
 *
 * 为什么不用库的 lockdownd_*：这个包里的 lockdownd_start_session 进函数后还没发包
 * 就返回，随后 lockdownd_client_free 触发 libmalloc 的
 * "pointer being freed was not allocated" 直接 abort（真机 .ips 已证实）。
 *
 * 改为只用库导出的 property_list_service 层自己走一遍 lockdown：
 *   QueryType → StartSession(HostID) → EnableSessionSSL（证书来自 App 内配对文件）
 *   → StartService
 * 服务连接仍交给库（mobilebackup2/afc），只是把服务描述符我们自己造出来。
 */

#include "pallas_bridge.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdarg.h>
#include <unistd.h>

typedef struct pallas_idevice *idevice_t;
typedef void *plist_t;

/* property_list_service（库导出符号） */
int property_list_service_client_new(idevice_t device, void *service, void **client);
int property_list_service_client_free(void *client);
int property_list_service_send_xml_plist(void *client, plist_t plist);
int property_list_service_receive_plist(void *client, plist_t *plist);
int property_list_service_enable_ssl(void *client);

/* plist */
plist_t plist_new_dict(void);
plist_t plist_new_string(const char *val);
void plist_dict_set_item(plist_t dict, const char *key, plist_t val);
plist_t plist_dict_get_item(plist_t dict, const char *key);
void plist_get_string_val(plist_t node, char **val);
void plist_get_uint_val(plist_t node, uint64_t *val);
void plist_get_bool_val(plist_t node, uint8_t *val);
void plist_free(plist_t plist);

char *pallas_pairing_string(const char *key);

static void ldlog(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void ldlog(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fputs("[Pallas/ld] ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}

static char *dict_string(plist_t dict, const char *key) {
    if (!dict || !key) return NULL;
    plist_t n = plist_dict_get_item(dict, key);
    if (!n) return NULL;
    char *out = NULL;
    plist_get_string_val(n, &out);
    return out;
}

static int send_request(void *sess, plist_t req) {
    int err = property_list_service_send_xml_plist(sess, req);
    plist_free(req);
    if (err != 0) { ldlog("发送请求失败: %d", err); return -1; }
    return 0;
}

int pallas_ld_open(idevice_t dev, void **sess) {
    *sess = NULL;
    pallas_svc_t ld = { 62078, 0, (char *)"com.apple.mobile.lockdown" };
    void *plsc = NULL;
    int err = property_list_service_client_new(dev, &ld, &plsc);
    if (err != 0 || !plsc) { ldlog("建立 lockdown 连接失败: %d", err); return -1; }

    plist_t resp = NULL;

    /* 1) QueryType */
    plist_t req = plist_new_dict();
    plist_dict_set_item(req, "Label", plist_new_string("Pallas"));
    plist_dict_set_item(req, "Request", plist_new_string("QueryType"));
    if (send_request(plsc, req) != 0) { /* skip free: 半初始化态调用库的 free 会 abort */; return -1; }
    err = property_list_service_receive_plist(plsc, &resp);
    if (err != 0 || !resp) { ldlog("QueryType 无回复: %d", err); /* skip free: 半初始化态调用库的 free 会 abort */; return -1; }
    char *type = dict_string(resp, "Type");
    ldlog("QueryType = %s", type ? type : "(空)");
    free(type);
    plist_free(resp);
    resp = NULL;

    /* 2) StartSession（HostID 必填；SystemBUID 可选） */
    char *host_id = pallas_pairing_string("HostID");
    if (!host_id) { ldlog("配对文件里没有 HostID"); /* skip free: 半初始化态调用库的 free 会 abort */; return -1; }
    char *sys_buid = pallas_pairing_string("SystemBUID");
    ldlog("StartSession HostID=%s", host_id);
    req = plist_new_dict();
    plist_dict_set_item(req, "Label", plist_new_string("Pallas"));
    plist_dict_set_item(req, "Request", plist_new_string("StartSession"));
    plist_dict_set_item(req, "HostID", plist_new_string(host_id));
    if (sys_buid) plist_dict_set_item(req, "SystemBUID", plist_new_string(sys_buid));
    free(host_id);
    free(sys_buid);
    if (send_request(plsc, req) != 0) { /* skip free: 半初始化态调用库的 free 会 abort */; return -1; }
    err = property_list_service_receive_plist(plsc, &resp);
    if (err != 0 || !resp) { ldlog("StartSession 无回复: %d", err); /* skip free: 半初始化态调用库的 free 会 abort */; return -1; }
    char *serr = dict_string(resp, "Error");
    if (serr) {
        ldlog("StartSession 被拒: %s", serr);
        free(serr);
        plist_free(resp);
        /* 半初始化状态下不解：库的 free 路径会 abort（真机 .ips 证实） */        return -1;
    }
    uint8_t need_ssl = 0;
    plist_t ssl_node = plist_dict_get_item(resp, "EnableSessionSSL");
    if (ssl_node) plist_get_bool_val(ssl_node, &need_ssl);
    plist_free(resp);
    resp = NULL;
    ldlog("StartSession 成功，EnableSessionSSL=%d", (int)need_ssl);

    /* 3) 开 TLS（证书来自 App 内配对文件，见 pallas_userpref.c） */
    if (need_ssl) {
        err = property_list_service_enable_ssl(plsc);
        if (err != 0) {
            ldlog("开启会话 SSL 失败: %d（配对记录里的证书是否可用？）", err);
            /* 半初始化状态下不解：库的 free 路径会 abort（真机 .ips 证实） */            return -1;
        }
        ldlog("会话 SSL 已开启");
    }

    *sess = plsc;
    return 0;
}

int pallas_ld_start_service(void *sess, const char *name, pallas_svc_t *out) {
    if (!sess || !name || !out) return -1;
    plist_t req = plist_new_dict();
    plist_dict_set_item(req, "Label", plist_new_string("Pallas"));
    plist_dict_set_item(req, "Request", plist_new_string("StartService"));
    plist_dict_set_item(req, "Service", plist_new_string(name));
    if (send_request(sess, req) != 0) return -1;

    plist_t resp = NULL;
    int err = property_list_service_receive_plist(sess, &resp);
    if (err != 0 || !resp) { ldlog("StartService(%s) 无回复: %d", name, err); return -1; }

    char *serr = dict_string(resp, "Error");
    if (serr) { ldlog("StartService(%s) 被拒: %s", name, serr); free(serr); plist_free(resp); return -1; }

    uint64_t port = 0;
    plist_t pnode = plist_dict_get_item(resp, "Port");
    if (pnode) plist_get_uint_val(pnode, &port);
    uint8_t ssl = 0;
    plist_t snode = plist_dict_get_item(resp, "EnableServiceSSL");
    if (snode) plist_get_bool_val(snode, &ssl);
    plist_free(resp);

    if (port == 0) { ldlog("StartService(%s) 没给端口", name); return -1; }
    memset(out, 0, sizeof(*out));
    out->port = (uint16_t)port;
    out->ssl_enabled = ssl;
    out->identifier = strdup(name);   /* 库可能会持有/释放，给堆内存更安全 */
    ldlog("StartService(%s) -> port %u, ssl=%d", name, out->port, (int)ssl);
    return 0;
}

int pallas_ld_get_string(void *sess, const char *key, char **out) {
    if (!sess || !key || !out) return -1;
    *out = NULL;
    plist_t req = plist_new_dict();
    plist_dict_set_item(req, "Label", plist_new_string("Pallas"));
    plist_dict_set_item(req, "Request", plist_new_string("GetValue"));
    plist_dict_set_item(req, "Key", plist_new_string(key));
    if (send_request(sess, req) != 0) return -1;

    plist_t resp = NULL;
    if (property_list_service_receive_plist(sess, &resp) != 0 || !resp) return -1;
    plist_t val = plist_dict_get_item(resp, "Value");
    if (val) plist_get_string_val(val, out);
    int rc = (*out) ? 0 : -1;
    plist_free(resp);
    return rc;
}

void pallas_ld_close(void *sess) {
    if (sess) property_list_service_client_free(sess);
}

/* v0.3.12：服务分级探测
 * 只做一件事：按给定的服务描述符建立连接（含 TLS），成功返回 0。
 * 用来区分「本机自连一律被拒」和「按服务分级（AFC 放行、backup2 拒绝）」。
 * 注意：无论成败都不调用库的 free——半初始化态 free 会 abort（真机 .ips 证实）。 */
int pallas_svc_tls_probe(void *device, pallas_svc_t *svc) {
    idevice_t dev = (idevice_t)device;
    if (!dev || !svc) return -1;
    void *plsc = NULL;
    int err = property_list_service_client_new(dev, svc, &plsc);
    if (err != 0 || !plsc) {
        ldlog("探测 %s -> 连接/TLS 失败: %d", svc->identifier ? svc->identifier : "?", err);
        return -1;
    }
    ldlog("探测 %s -> 连接/TLS 成功", svc->identifier ? svc->identifier : "?");
    return 0;
}

/* v0.3.13：真实首包探测
 * 上一版证明「连得上、TLS 也能过」，但 backup2 一过握手就被 RST。
 * 这里直接问三个服务要真实数据，看是「本机自连只放行部分服务」还是「backup2 另有要求」：
 *   afc        → 读根目录，能拿到条目说明服务真的在工作
 *   instproxy  → browse 已装 App
 *   backup2    → mode 0 被动等首包；mode 1 主动先发版本交换再读
 * 同样不调用任何 free：半初始化即释放会 abort。 */
typedef struct pallas_idevice *pallas_idevice_ref;
int afc_client_new(pallas_idevice_ref device, void *service, void **client);
int afc_read_directory(void *client, const char *path, char ***dirlist);
int instproxy_client_new(pallas_idevice_ref device, void *service, void **client);
int instproxy_browse(void *client, plist_t client_options, plist_t *result);
plist_t plist_new_array(void);
void plist_array_append_item(plist_t array, plist_t item);
plist_t plist_new_uint(uint64_t val);

int pallas_svc_proto_probe(void *device, pallas_svc_t *svc, int mode) {
    pallas_idevice_ref dev = (pallas_idevice_ref)device;
    if (!dev || !svc) return -1;
    const char *id = svc->identifier ? svc->identifier : "";

    if (strstr(id, "com.apple.afc") == id) {
        void *afc = NULL;
        int err = afc_client_new(dev, svc, &afc);
        if (err != 0 || !afc) { ldlog("AFC 建连失败: %d", err); return -2; }
        char **list = NULL;
        err = afc_read_directory(afc, "/", &list);
        int n = 0;
        if (list) { while (list[n]) n++; }
        ldlog("AFC 读根目录 -> err=%d 条目=%d %s", err, n,
              (err == 0 && n > 0) ? "（服务真的在工作）" : "（没拿到数据）");
        return err;
    }

    if (strstr(id, "installation_proxy")) {
        void *ipc = NULL;
        int err = instproxy_client_new(dev, svc, &ipc);
        if (err != 0 || !ipc) { ldlog("instproxy 建连失败: %d", err); return -2; }
        plist_t res = NULL;
        err = instproxy_browse(ipc, NULL, &res);
        ldlog("instproxy browse -> err=%d %s", err, res ? "（有返回）" : "（无返回）");
        if (res) plist_free(res);
        return err;
    }

    /* backup2 */
    void *plsc = NULL;
    int err = property_list_service_client_new(dev, svc, &plsc);
    if (err != 0 || !plsc) { ldlog("backup2 建连/TLS 失败: %d", err); return -2; }
    if (mode == 1) {
        plist_t arr = plist_new_array();
        plist_array_append_item(arr, plist_new_string("DLMessageVersionExchange"));
        plist_array_append_item(arr, plist_new_uint(400));
        plist_array_append_item(arr, plist_new_uint(0));
        int serr = property_list_service_send_xml_plist(plsc, arr);
        plist_free(arr);
        ldlog("backup2 已主动发版本交换: err=%d", serr);
    }
    plist_t in = NULL;
    err = property_list_service_receive_plist(plsc, &in);
    if (in) plist_free(in);
    ldlog("backup2 读首包 -> %d %s", err, err == 0 ? "（收到设备回话）" : "（没收到，连接被重置）");
    return err;
}

