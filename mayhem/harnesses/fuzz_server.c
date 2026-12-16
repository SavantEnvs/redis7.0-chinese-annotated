/*
 * In-process Redis server harness. One source, four entry modes chosen at compile time
 * (FUZZ_MODE):
 *
 *   FUZZ_MODE_RESP     the input is raw client bytes (RESP multibulk or inline commands) fed to
 *                      processInputBuffer() of a client, exactly like bytes read from a socket.
 *   FUZZ_MODE_RESTORE  the input is a DUMP payload: RESTORE k 0 <input> REPLACE, then a fixed set
 *                      of read/write commands on k (model: tests/integration/corrupt-dump-fuzzer.tcl).
 *   FUZZ_MODE_EVAL     the input is a Lua script: EVAL <input> 1 k a b.
 *   FUZZ_MODE_FUNCTION the input is a function library: FUNCTION LOAD REPLACE <input>, then
 *                      FUNCTION LIST WITHCODE / DUMP and FCALL of common names.
 *
 * Every command reaches the server through the normal client path (processInputBuffer ->
 * processCommand -> call), as the bytes of a RESP request.
 *
 * Commands are allow-listed by command group at start-up (data types, scripting, transactions,
 * pub/sub, generic key commands). Server administration (SHUTDOWN, DEBUG, CONFIG, SAVE, REPLICAOF,
 * ACL, MODULE, ...), connection and cluster commands are removed from the command table, because
 * they end the process, fork, touch the disk or the network, or change process-wide settings that
 * would leak into later inputs. MIGRATE (outbound connect) and SCRIPT DEBUG (forks) are removed too.
 * Lua's redis.call() looks commands up in the same table, so it obeys the same allow-list.
 *
 * State kept across inputs on purpose: the initialised server (command table, shared objects,
 * config, Lua VM). Per-input state is reset after every input: all databases and the function
 * libraries are emptied (emptyData), the Lua script cache is reset (scriptingReset), and the
 * client is freed (which drops its MULTI state, subscriptions and buffers).
 */
#include "server.h"
#include "functions.h"

#include <locale.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/time.h>

#ifndef FUZZ_MODE
#define FUZZ_MODE FUZZ_MODE_RESP
#endif
#define FUZZ_MODE_RESP 0
#define FUZZ_MODE_RESTORE 1
#define FUZZ_MODE_EVAL 2
#define FUZZ_MODE_FUNCTION 3

/* Defined in server.c / config.c / eval.c but not declared in server.h. */
void scriptingReset(int async);
void initServerConfig(void);
void initServer(void);
void InitServerLast(void);
void loadServerConfigFromString(char *config);

static int allowed_group(int group) {
    switch (group) {
    case COMMAND_GROUP_GENERIC:
    case COMMAND_GROUP_STRING:
    case COMMAND_GROUP_LIST:
    case COMMAND_GROUP_SET:
    case COMMAND_GROUP_SORTED_SET:
    case COMMAND_GROUP_HASH:
    case COMMAND_GROUP_PUBSUB:
    case COMMAND_GROUP_TRANSACTIONS:
    case COMMAND_GROUP_SCRIPTING:
    case COMMAND_GROUP_HYPERLOGLOG:
    case COMMAND_GROUP_GEO:
    case COMMAND_GROUP_STREAM:
    case COMMAND_GROUP_BITMAP:
        return 1;
    default:
        return 0;
    }
}

static int allowed_extra(const char *name) {
    /* Harmless connection-group commands that only touch the calling client. */
    return !strcasecmp(name, "ping") || !strcasecmp(name, "echo") || !strcasecmp(name, "select");
}

static void apply_allow_list(void) {
    list *drop = listCreate();
    dictIterator *di = dictGetIterator(server.commands);
    dictEntry *de;
    while ((de = dictNext(di)) != NULL) {
        struct redisCommand *cmd = dictGetVal(de);
        const char *name = dictGetKey(de);
        if ((!allowed_group(cmd->group) && !allowed_extra(name)) || !strcasecmp(name, "migrate"))
            listAddNodeTail(drop, sdsnew(name));
    }
    dictReleaseIterator(di);

    listIter li;
    listNode *ln;
    listRewind(drop, &li);
    while ((ln = listNext(&li)) != NULL) {
        dictDelete(server.commands, ln->value);
        sdsfree(ln->value);
    }
    listRelease(drop);

    /* SCRIPT DEBUG YES forks a debugging child on the next EVAL. */
    sds script = sdsnew("script");
    struct redisCommand *sc = dictFetchValue(server.commands, script);
    if (sc && sc->subcommands_dict) {
        sds sub = sdsnew("debug");
        dictDelete(sc->subcommands_dict, sub);
        sdsfree(sub);
    }
    sdsfree(script);
}

int LLVMFuzzerInitialize(int *argc, char ***argv) {
    (void)argc;
    (void)argv;
    struct timeval tv;
    uint8_t hashseed[16] = {0};

    /* Same order as main() in src/server.c; a fixed seed keeps runs reproducible. */
    setlocale(LC_COLLATE, "");
    tzset();
    gettimeofday(&tv, NULL);
    init_genrand64(0x5eed);
    crc64_init();
    umask(server.umask = umask(0777));
    dictSetHashFunctionSeed(hashseed);

    initServerConfig();
    ACLInit();
    moduleInitModulesSystem();

    char config[] =
        "port 0\n"
        "save \"\"\n"
        "appendonly no\n"
        "loglevel warning\n"
        "logfile \"\"\n"
        "sanitize-dump-payload yes\n"
        "proto-max-bulk-len 1048576\n"
        "io-threads 1\n"
        "lazyfree-lazy-user-del no\n"
        "lazyfree-lazy-user-flush no\n";
    loadServerConfigFromString(config);

    /* initServer() exits when the server listens nowhere, so give it a private unix socket in
     * the scratch dir; the path is unlinked right after (the listener fd stays, unused). */
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    char sock[512];
    snprintf(sock, sizeof(sock), "%s/fuzz-redis-%ld.sock", tmp, (long)getpid());
    unlink(sock);
    zfree(server.unixsocket);
    server.unixsocket = zstrdup(sock);

    initServer();
    unlink(sock);
    moduleInitModulesSystemLast();
    InitServerLast();

    /* DUMP payloads end in a CRC64; without this RESTORE stops at the checksum. */
    server.skip_checksum_validation = 1;

    apply_allow_list();
    return 0;
}

/* Append one command, RESP-encoded, to the client's query buffer. */
static void append_cmd(client *c, int argc, const char **argv, const size_t *lens) {
    c->querybuf = sdscatprintf(c->querybuf, "*%d\r\n", argc);
    for (int j = 0; j < argc; j++) {
        size_t len = lens && lens[j] != (size_t)-1 ? lens[j] : strlen(argv[j]);
        c->querybuf = sdscatprintf(c->querybuf, "$%zu\r\n", len);
        c->querybuf = sdscatlen(c->querybuf, argv[j], len);
        c->querybuf = sdscatlen(c->querybuf, "\r\n", 2);
    }
}

#define CMD(c, ...)                                                                \
    do {                                                                           \
        const char *_a[] = {__VA_ARGS__};                                          \
        append_cmd((c), (int)(sizeof(_a) / sizeof(_a[0])), _a, NULL);              \
    } while (0)

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    client *c = createClient(NULL);
    /* Blocking commands reply as if timed out instead of parking the client (as for Lua/MULTI). */
    c->flags |= CLIENT_DENY_BLOCKING;
    c->resp = 2;

#if FUZZ_MODE == FUZZ_MODE_RESP
    c->querybuf = sdscatlen(c->querybuf, data, size);
#elif FUZZ_MODE == FUZZ_MODE_RESTORE
    {
        const char *a[] = {"RESTORE", "k", "0", (const char *)data, "REPLACE"};
        size_t l[] = {(size_t)-1, (size_t)-1, (size_t)-1, size, (size_t)-1};
        append_cmd(c, 5, a, l);
        CMD(c, "TYPE", "k");
        CMD(c, "OBJECT", "ENCODING", "k");
        CMD(c, "DUMP", "k");
        CMD(c, "GETRANGE", "k", "0", "-1");
        CMD(c, "APPEND", "k", "x");
        CMD(c, "LRANGE", "k", "0", "-1");
        CMD(c, "LINDEX", "k", "1");
        CMD(c, "LINSERT", "k", "BEFORE", "a", "b");
        CMD(c, "LREM", "k", "1", "a");
        CMD(c, "LPOS", "k", "a");
        CMD(c, "LPOP", "k");
        CMD(c, "RPUSH", "k", "z");
        CMD(c, "SMEMBERS", "k");
        CMD(c, "SISMEMBER", "k", "a");
        CMD(c, "SRANDMEMBER", "k", "-5");
        CMD(c, "SADD", "k", "z");
        CMD(c, "SPOP", "k");
        CMD(c, "ZRANGE", "k", "0", "-1", "WITHSCORES");
        CMD(c, "ZRANGEBYLEX", "k", "-", "+");
        CMD(c, "ZRANDMEMBER", "k", "-5", "WITHSCORES");
        CMD(c, "ZSCORE", "k", "a");
        CMD(c, "ZADD", "k", "1", "z");
        CMD(c, "ZPOPMIN", "k");
        CMD(c, "HGETALL", "k");
        CMD(c, "HRANDFIELD", "k", "-5", "WITHVALUES");
        CMD(c, "HGET", "k", "a");
        CMD(c, "HSET", "k", "z", "1");
        CMD(c, "HDEL", "k", "a");
        CMD(c, "XRANGE", "k", "-", "+");
        CMD(c, "XREVRANGE", "k", "+", "-", "COUNT", "3");
        CMD(c, "XINFO", "STREAM", "k", "FULL");
        CMD(c, "XINFO", "GROUPS", "k");
        CMD(c, "XLEN", "k");
        CMD(c, "XADD", "k", "*", "f", "v");
        CMD(c, "XTRIM", "k", "MAXLEN", "2");
        CMD(c, "PFCOUNT", "k");
        CMD(c, "SCAN", "0");
        CMD(c, "SORT", "k", "ALPHA");
        CMD(c, "DEL", "k");
    }
#elif FUZZ_MODE == FUZZ_MODE_EVAL
    {
        const char *a[] = {"EVAL", (const char *)data, "1", "k", "a", "b"};
        size_t l[] = {(size_t)-1, size, (size_t)-1, (size_t)-1, (size_t)-1, (size_t)-1};
        append_cmd(c, 6, a, l);
    }
#elif FUZZ_MODE == FUZZ_MODE_FUNCTION
    {
        const char *a[] = {"FUNCTION", "LOAD", "REPLACE", (const char *)data};
        size_t l[] = {(size_t)-1, (size_t)-1, (size_t)-1, size};
        append_cmd(c, 4, a, l);
        CMD(c, "FUNCTION", "LIST", "WITHCODE");
        CMD(c, "FUNCTION", "DUMP");
        CMD(c, "FUNCTION", "STATS");
        CMD(c, "FCALL", "f", "1", "k", "a");
        CMD(c, "FCALL_RO", "f", "1", "k", "a");
        CMD(c, "FCALL", "g", "0", "a", "b");
    }
#else
#error unknown FUZZ_MODE
#endif

    processInputBuffer(c);
    freeClient(c);
    server.current_client = NULL;

    /* Reset per-input state: keys in every db, function libraries, Lua script cache. */
    emptyData(-1, EMPTYDB_NO_FLAGS, NULL);
    scriptingReset(0);
    return 0;
}
