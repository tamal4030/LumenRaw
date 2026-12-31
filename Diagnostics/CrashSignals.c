#include "CrashSignals.h"
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>

// Open once, before registering the handlers. The file is archived on the next
// launch. Never share a lock, heap, Swift runtime or file handle with LogStore.
static volatile sig_atomic_t crashFD = -1;

static void appendBytes(const char *bytes, size_t count) {
    while (count > 0) {
        ssize_t n = write(crashFD, bytes, count);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return;
        bytes += n;
        count -= (size_t)n;
    }
}

void LRWriteException(const char *bytes, size_t count) {
    appendBytes(bytes, count);
}

#define RECORD(name) case name: appendBytes("Fatal signal " #name "\n", sizeof("Fatal signal " #name "\n") - 1); break

static void recordSignal(int number) {
    switch (number) {
        RECORD(SIGABRT);
        RECORD(SIGSEGV);
        RECORD(SIGBUS);
        RECORD(SIGILL);
        RECORD(SIGTRAP);
    }
    // Preserve the normal fatal termination and system crash report.
    signal(number, SIG_DFL);
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, number);
    sigprocmask(SIG_UNBLOCK, &mask, NULL);
    raise(number);
    _exit(128 + number);
}

int LRInstallCrashSignals(const char *path) {
    int fd = open(path, O_CREAT | O_APPEND | O_WRONLY | O_CLOEXEC, 0600);
    if (fd < 0) return errno;
    // Alternate stacks are per-thread. Install on the launching thread
    // only and respect any stack already supplied by the runtime.
    static _Alignas(16) unsigned char storage[64 * 1024];
    stack_t previous = {0};
    stack_t alternate = {.ss_sp = storage, .ss_size = sizeof(storage)};
    if (sigaltstack(NULL, &previous) != 0 ||
        ((previous.ss_flags & SS_DISABLE) && sigaltstack(&alternate, NULL) != 0)) {
        const int error = errno;
        close(fd);
        return error;
    }
    crashFD = fd;
    const int signals[] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP };
    struct sigaction action = {0};
    struct sigaction old[sizeof(signals) / sizeof(signals[0])];
    action.sa_flags = SA_ONSTACK;
    action.sa_handler = recordSignal;
    sigemptyset(&action.sa_mask);
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); ++i) {
        if (sigaction(signals[i], &action, &old[i]) != 0) {
            const int error = errno;
            while (i > 0) {
                --i;
                sigaction(signals[i], &old[i], NULL);
            }
            crashFD = -1;
            close(fd);
            if (previous.ss_flags & SS_DISABLE) sigaltstack(&previous, NULL);
            return error;
        }
    }
    return 0;
}
