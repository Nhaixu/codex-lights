#pragma once
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <zstd.h>

// A read-only FILE lets the regular JSONL scanner bound line lengths identically.
// Never materialize a decompressed copy of the conversation.
typedef struct {
    FILE *source;
    ZSTD_DStream *stream;
    ZSTD_inBuffer input;
    size_t remaining;
    unsigned char bytes[131072];
} LightsArchive;

static int lightsArchiveRead(void *cookie, char *buffer, int count) {
    LightsArchive *a = (LightsArchive *)cookie;
    ZSTD_outBuffer output = {buffer, (size_t)count, 0};
    while (!output.pos) {
        if (a->input.pos == a->input.size) {
            size_t n = fread(a->bytes, 1, sizeof(a->bytes), a->source);
            if (!n) {
                if (a->remaining == 0 && !ferror(a->source)) return 0;
                errno = EIO;
                return -1; // truncated frame
            }
            a->input = (ZSTD_inBuffer){a->bytes, n, 0};
        }
        a->remaining = ZSTD_decompressStream(a->stream, &output, &a->input);
        if (ZSTD_isError(a->remaining)) {
            errno = EIO;
            return -1;
        }
    }
    return (int)output.pos;
}

static int lightsArchiveClose(void *cookie) {
    LightsArchive *a = (LightsArchive *)cookie;
    ZSTD_freeDStream(a->stream);
    if (a->source) fclose(a->source);
    free(a);
    return 0;
}

static inline FILE *lightsOpenArchive(const char *path) {
    LightsArchive *a = (LightsArchive *)calloc(1, sizeof(*a));
    if (!a) return NULL;
    a->source = fopen(path, "rb");
    a->stream = ZSTD_createDStream();
    FILE *file = NULL;
    if (a->source && a->stream && !ZSTD_isError(ZSTD_initDStream(a->stream))) {
        a->remaining = 1;
        file = funopen(a, lightsArchiveRead, NULL, NULL, lightsArchiveClose);
    }
    if (!file) lightsArchiveClose(a);
    return file;
}
