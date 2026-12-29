#pragma once
#include <stddef.h>

int LRInstallCrashSignals(const char * _Nonnull path);
void LRWriteException(const char * _Nonnull bytes, size_t count);
