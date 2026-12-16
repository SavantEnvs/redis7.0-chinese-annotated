/*
 * hiredis reply reader: the RESP2/RESP3 parser redis-cli, redis-benchmark and sentinel use on
 * bytes sent by a (possibly untrusted) server. Feed the input, pull replies until the reader
 * has no complete reply left or reports a protocol error, free every reply object.
 * Uses hiredis' own public API and default reply functions (read.h / hiredis.h).
 */
#include <stddef.h>
#include <stdint.h>
#include "hiredis.h"

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    redisReader *r = redisReaderCreate();
    if (r == NULL) return 0;
    if (redisReaderFeed(r, (const char *)data, size) == REDIS_OK) {
        void *reply = NULL;
        while (redisReaderGetReply(r, &reply) == REDIS_OK && reply != NULL) {
            freeReplyObject(reply);
            reply = NULL;
        }
    }
    redisReaderFree(r);
    return 0;
}
