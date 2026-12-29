#include "../Diagnostics/CrashSignals.h"
#include <assert.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

// Exercise the real handlers in isolated children, never in the app or test host.
int main(int argc, char **argv) {
    assert(argc == 2);
    const int signals[] = {SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP};
    const char *names[] = {"SIGABRT", "SIGSEGV", "SIGBUS", "SIGILL", "SIGTRAP"};
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        pid_t child = fork();
        assert(child >= 0);
        if (child == 0) {
            if (LRInstallCrashSignals(argv[1]) != 0) _exit(1);
            LRWriteException("Stack\n", 6);
            raise(signals[i]);
            _exit(2);
        }
        int status = 0;
        assert(waitpid(child, &status, 0) == child);
        assert(WIFSIGNALED(status) && WTERMSIG(status) == signals[i]);
        FILE *file = fopen(argv[1], "r");
        assert(file != NULL);
        char report[128] = {0};
        assert(fread(report, 1, sizeof(report) - 1, file) > 0);
        assert(strstr(report, "Stack\nFatal signal ") == report && strstr(report, names[i]));
        fclose(file);
        assert(unlink(argv[1]) == 0);
    }
    puts("PASS  Five fatal signal handlers persist, append and re-raise");
    return 0;
}
