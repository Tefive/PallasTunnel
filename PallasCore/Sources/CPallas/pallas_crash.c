/* Pallas 崩溃取证：把信号 + 调用栈直接写进 pallas.log（fd 2 已被 App 重定向到该文件）。
 * 用途：库内部崩溃时不再只留一行错误码，而是给出“崩在哪个函数”。 */

#include <execinfo.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>
#include <stdio.h>
#include <stdlib.h>

/* iOS 的 execinfo.h 声明了这两个；显式再声明一次，避免某些 SDK/编译选项下被当成隐式声明 */
extern int backtrace(void **buffer, int size);
extern char **backtrace_symbols(void *const *buffer, int size);

static void pallas_crash_handler(int sig) {
    char head[160];
    int n = snprintf(head, sizeof(head), "\n[Pallas] ==== CRASH signal %d ====\n", sig);
    if (n > 0) write(2, head, (size_t)n);

    void *frames[96];
    int count = backtrace(frames, 96);
    char **syms = backtrace_symbols(frames, count);
    if (syms) {
        for (int i = 0; i < count; i++) {
            if (syms[i]) {
                write(2, syms[i], strlen(syms[i]));
                write(2, "\n", 1);
            }
        }
    }
    write(2, "[Pallas] ==== CRASH end ====\n", 29);

    /* 交回系统默认处理，保证系统仍能生成 .ips */
    signal(sig, SIG_DFL);
    raise(sig);
}

void pallas_install_crash_handler(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = pallas_crash_handler;
    sa.sa_flags = SA_NODEFER;
    sigemptyset(&sa.sa_mask);

    int sigs[] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP };
    for (unsigned i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
        sigaction(sigs[i], &sa, NULL);
    }
}
