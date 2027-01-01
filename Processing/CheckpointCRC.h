#pragma once
#include <stdint.h>
#include <stddef.h>
uint32_t LRCRC32C(uint32_t seed, const void *bytes, size_t length);

// Packed checkpoint v2 is a sequence of length-prefixed independent chunks.
// Each covers at most 16384 RGBA words of four floats (256 KiB).
size_t LRPackChunk(const void *rgba, size_t pixels, void *packed, size_t capacity);
int LRUnpackChunk(const void *packed, size_t bytes, void *rgba, size_t pixels);
