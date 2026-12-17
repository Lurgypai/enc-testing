#include "bench_common.h"

#include <ctype.h>
#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>

const char *eb_prog = "enc_bench";

void eb_die(const char *fmt, ...)
{
    int rank = -1, initialized = 0, finalized = 0;
    MPI_Initialized(&initialized);
    MPI_Finalized(&finalized);
    if (initialized && !finalized)
        MPI_Comm_rank(MPI_COMM_WORLD, &rank);
    fprintf(stderr, "%s: rank %d: ERROR: ", eb_prog, rank);
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    fflush(stderr);
    if (initialized && !finalized) {
        /* Give the launcher a moment to forward the message: MPI_Abort can
         * kill every process before their stderr has been relayed (seen
         * with MPICH Hydra, where the message was lost in most 2-rank
         * runs). */
        const struct timespec pause = {0, 300 * 1000 * 1000};
        nanosleep(&pause, NULL);
        MPI_Abort(MPI_COMM_WORLD, 1);
    }
    exit(1);
}

void eb_mpi_check(int rc, const char *what)
{
    if (rc == MPI_SUCCESS)
        return;
    char msg[MPI_MAX_ERROR_STRING];
    int len = 0;
    if (MPI_Error_string(rc, msg, &len) != MPI_SUCCESS)
        snprintf(msg, sizeof msg, "error code %d", rc);
    eb_die("%s failed: %s", what, msg);
}

const char *eb_enc_status_name(enc_status status)
{
    switch (status) {
        case ENC_OK: return "ENC_OK";
        case ENC_ERR_INVALID_ARGUMENT: return "ENC_ERR_INVALID_ARGUMENT";
        case ENC_ERR_UNSUPPORTED: return "ENC_ERR_UNSUPPORTED";
        case ENC_ERR_BUFFER_TOO_SMALL: return "ENC_ERR_BUFFER_TOO_SMALL";
        case ENC_ERR_NO_MEMORY: return "ENC_ERR_NO_MEMORY";
        case ENC_ERR_BACKEND: return "ENC_ERR_BACKEND";
        case ENC_ERR_AUTHENTICATION: return "ENC_ERR_AUTHENTICATION";
    }
    return "unknown enc_status";
}

void eb_enc_check(enc_status status, const char *what)
{
    if (status != ENC_OK)
        eb_die("%s failed: %s (%d)", what, eb_enc_status_name(status), (int)status);
}

int eb_parse_u64(const char *text, uint64_t *out)
{
    if (!text || !isdigit((unsigned char)text[0]))
        return -1;
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(text, &end, 10);
    if (errno || *end)
        return -1;
    *out = v;
    return 0;
}

int eb_parse_size(const char *text, uint64_t *out)
{
    if (!text || !isdigit((unsigned char)text[0]))
        return -1;
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(text, &end, 10);
    if (errno)
        return -1;
    uint64_t mult = 1;
    if (*end) {
        static const char units[] = "KMGT";
        const char *u = strchr(units, toupper((unsigned char)*end));
        if (!u)
            return -1;
        end++;
        int binary = 0;
        if (*end == 'i') {
            binary = 1;
            end++;
        }
        if (*end == 'B')
            end++;
        if (*end)
            return -1;
        for (const char *p = units; p <= u; p++)
            mult *= binary ? 1024u : 1000u;
    }
    if (v > UINT64_MAX / mult)
        return -1;
    *out = v * mult;
    return 0;
}

int eb_parse_suite(const char *text, eb_suite *out)
{
    if (!strcmp(text, "none"))
        *out = EB_SUITE_NONE;
    else if (!strcmp(text, "aes-256-gcm"))
        *out = EB_SUITE_AES_256_GCM;
    else if (!strcmp(text, "chacha20-poly1305"))
        *out = EB_SUITE_CHACHA20_POLY1305;
    else
        return -1;
    return 0;
}

const char *eb_suite_name(eb_suite suite)
{
    switch (suite) {
        case EB_SUITE_NONE: return "none";
        case EB_SUITE_AES_256_GCM: return "aes-256-gcm";
        case EB_SUITE_CHACHA20_POLY1305: return "chacha20-poly1305";
    }
    return "unknown";
}

enc_suite eb_suite_to_enc(eb_suite suite)
{
    return suite == EB_SUITE_AES_256_GCM ? ENC_SUITE_AES_256_GCM : ENC_SUITE_CHACHA20_POLY1305;
}

int eb_parse_lib(const char *text, enc_library *out)
{
    if (!strcmp(text, "gcrypt"))
        *out = enc_lib_gcrypt;
    else if (!strcmp(text, "nettle"))
        *out = enc_lib_nettle;
    else
        return -1;
    return 0;
}

const char *eb_lib_name(enc_library lib)
{
    switch (lib) {
        case enc_lib_gcrypt: return "gcrypt";
        case enc_lib_nettle: return "nettle";
        default: return "unknown";
    }
}

int eb_parse_layout(const char *text, eb_layout *out)
{
    if (!strcmp(text, "shared"))
        *out = EB_LAYOUT_SHARED;
    else if (!strcmp(text, "per-rank"))
        *out = EB_LAYOUT_PER_RANK;
    else
        return -1;
    return 0;
}

const char *eb_layout_name(eb_layout layout)
{
    return layout == EB_LAYOUT_SHARED ? "shared" : "per-rank";
}

void eb_wipe(void *buf, size_t len)
{
    volatile unsigned char *p = buf;
    for (size_t i = 0; i < len; i++)
        p[i] = 0;
}

static int hex_value(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    c = (char)tolower((unsigned char)c);
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    return -1;
}

const char *eb_load_key(unsigned char *key, size_t key_size)
{
    const char *hex = getenv("EW_KEY");
    if (!hex || !*hex)
        return "EW_KEY is not set; an encrypted suite needs a hex key, e.g. export EW_KEY=\"$(openssl rand -hex 32)\"";
    if (strlen(hex) != 2 * key_size) {
        static char msg[128];
        snprintf(msg, sizeof msg, "EW_KEY must be exactly %zu hex characters (%zu-bit key)",
                 2 * key_size, 8 * key_size);
        return msg;
    }
    for (size_t i = 0; i < key_size; i++) {
        int hi = hex_value(hex[2 * i]), lo = hex_value(hex[2 * i + 1]);
        if (hi < 0 || lo < 0) {
            eb_wipe(key, key_size);
            return "EW_KEY contains a non-hex character";
        }
        key[i] = (unsigned char)(hi << 4 | lo);
    }
    return NULL;
}

static inline uint64_t splitmix64(uint64_t x)
{
    x += UINT64_C(0x9E3779B97F4A7C15);
    x = (x ^ (x >> 30)) * UINT64_C(0xBF58476D1CE4E5B9);
    x = (x ^ (x >> 27)) * UINT64_C(0x94D049BB133111EB);
    return x ^ (x >> 31);
}

void eb_fill_plain(unsigned char *buf, uint64_t offset, size_t len)
{
    size_t i = 0;
    /* Unaligned head and tail byte by byte; aligned words in between. */
    while (i < len && ((offset + i) & 7u)) {
        uint64_t o = offset + i;
        buf[i++] = (unsigned char)(splitmix64(o >> 3) >> (8 * (o & 7u)));
    }
    for (; i + 8 <= len; i += 8) {
        uint64_t w = splitmix64((offset + i) >> 3);
        for (int b = 0; b < 8; b++)
            buf[i + b] = (unsigned char)(w >> (8 * b));
    }
    while (i < len) {
        uint64_t o = offset + i;
        buf[i++] = (unsigned char)(splitmix64(o >> 3) >> (8 * (o & 7u)));
    }
}

void eb_make_nonce(unsigned char nonce[EB_NONCE_SIZE], uint32_t trial, uint64_t chunk)
{
    for (int i = 0; i < 4; i++)
        nonce[i] = (unsigned char)(trial >> (24 - 8 * i));
    for (int i = 0; i < 8; i++)
        nonce[4 + i] = (unsigned char)(chunk >> (56 - 8 * i));
}

void eb_distribute(uint64_t n, uint64_t p, uint64_t r, uint64_t *first, uint64_t *count)
{
    uint64_t q = n / p, rem = n % p;
    *count = q + (r < rem ? 1 : 0);
    *first = r * q + (r < rem ? r : rem);
}

uint64_t eb_num_chunks(uint64_t total, uint64_t chunk)
{
    return total / chunk + (total % chunk ? 1 : 0);
}

uint64_t eb_chunk_len(uint64_t total, uint64_t chunk, uint64_t index)
{
    uint64_t start = index * chunk;
    return total - start < chunk ? total - start : chunk;
}

uint64_t eb_range_plain(uint64_t total, uint64_t chunk, uint64_t first, uint64_t count)
{
    if (!count)
        return 0;
    /* Chunks before the global last one are full and start below total, so
     * neither product overflows. */
    const uint64_t last = first + count; /* <= num_chunks */
    const uint64_t end = last >= eb_num_chunks(total, chunk) ? total : last * chunk;
    return end - first * chunk;
}

int eb_mul_u64(uint64_t a, uint64_t b, uint64_t *out)
{
    return __builtin_mul_overflow(a, b, out) ? -1 : 0;
}

int eb_add_u64(uint64_t a, uint64_t b, uint64_t *out)
{
    return __builtin_add_overflow(a, b, out) ? -1 : 0;
}

int eb_file_size(uint64_t total, uint64_t chunk, uint64_t tag, uint64_t first, uint64_t count, uint64_t *out)
{
    uint64_t tags, size;
    if (eb_mul_u64(count, tag, &tags) || eb_add_u64(eb_range_plain(total, chunk, first, count), tags, &size) ||
        eb_add_u64(size, EB_HEADER_SIZE, &size) || size > (uint64_t)INT64_MAX)
        return -1;
    *out = size;
    return 0;
}

size_t eb_to_size(uint64_t v, const char *what)
{
    if (v > SIZE_MAX)
        eb_die("%s: %" PRIu64 " bytes does not fit in size_t", what, v);
    return (size_t)v;
}

MPI_Offset eb_to_offset(uint64_t v, const char *what)
{
    /* MPI_Offset is a signed integer at least 64 bits wide in practice. */
    if (sizeof(MPI_Offset) < sizeof(int64_t) || v > (uint64_t)INT64_MAX)
        eb_die("%s: offset %" PRIu64 " does not fit in MPI_Offset", what, v);
    return (MPI_Offset)v;
}

static void put32(unsigned char *p, uint32_t v)
{
    for (int i = 0; i < 4; i++)
        p[i] = (unsigned char)(v >> (8 * i));
}

static void put64(unsigned char *p, uint64_t v)
{
    for (int i = 0; i < 8; i++)
        p[i] = (unsigned char)(v >> (8 * i));
}

static uint32_t get32(const unsigned char *p)
{
    uint32_t v = 0;
    for (int i = 3; i >= 0; i--)
        v = v << 8 | p[i];
    return v;
}

static uint64_t get64(const unsigned char *p)
{
    uint64_t v = 0;
    for (int i = 7; i >= 0; i--)
        v = v << 8 | p[i];
    return v;
}

void eb_header_encode(const eb_header *h, unsigned char out[EB_HEADER_SIZE])
{
    memset(out, 0, EB_HEADER_SIZE);
    memcpy(out, EB_MAGIC, 8);
    put32(out + 8, h->version);
    put32(out + 12, h->header_size);
    put32(out + 16, h->suite);
    put32(out + 20, h->layout);
    put32(out + 24, h->tag_size);
    put32(out + 28, h->nonce_size);
    put32(out + 32, h->trial);
    put32(out + 36, h->nranks);
    put32(out + 40, h->file_rank);
    /* 44..47 reserved */
    put64(out + 48, h->total_bytes);
    put64(out + 56, h->chunk_size);
    put64(out + 64, h->first_chunk);
    put64(out + 72, h->num_chunks);
    /* 80..127 reserved */
}

const char *eb_header_decode(const unsigned char in[EB_HEADER_SIZE], eb_header *h)
{
    if (memcmp(in, EB_MAGIC, 8))
        return "bad magic (not an enc_bench file)";
    h->version = get32(in + 8);
    h->header_size = get32(in + 12);
    h->suite = get32(in + 16);
    h->layout = get32(in + 20);
    h->tag_size = get32(in + 24);
    h->nonce_size = get32(in + 28);
    h->trial = get32(in + 32);
    h->nranks = get32(in + 36);
    h->file_rank = get32(in + 40);
    h->total_bytes = get64(in + 48);
    h->chunk_size = get64(in + 56);
    h->first_chunk = get64(in + 64);
    h->num_chunks = get64(in + 72);
    if (h->version != EB_FORMAT_VERSION)
        return "unsupported format version";
    if (h->header_size != EB_HEADER_SIZE)
        return "unexpected header size";
    if (h->suite > EB_SUITE_CHACHA20_POLY1305)
        return "unknown suite";
    if (h->layout > EB_LAYOUT_PER_RANK)
        return "unknown layout";
    if (h->chunk_size == 0 || h->nranks == 0)
        return "zero chunk size or rank count";
    if (h->suite == EB_SUITE_NONE ? (h->tag_size || h->nonce_size)
                                  : (h->nonce_size != EB_NONCE_SIZE || h->tag_size == 0 ||
                                     h->tag_size > EB_MAX_TAG_SIZE))
        return "inconsistent nonce/tag size";
    for (size_t i = 44; i < 48; i++)
        if (in[i])
            return "nonzero reserved bytes (44..47)";
    for (size_t i = 80; i < EB_HEADER_SIZE; i++)
        if (in[i])
            return "nonzero reserved bytes (80..127)";
    const uint64_t nchunks = eb_num_chunks(h->total_bytes, h->chunk_size);
    if (h->first_chunk > nchunks || h->num_chunks > nchunks - h->first_chunk)
        return "chunk range exceeds payload";
    if (h->layout == EB_LAYOUT_SHARED
            ? (h->file_rank != EB_FILE_RANK_SHARED || h->first_chunk != 0 || h->num_chunks != nchunks)
            : h->file_rank >= h->nranks)
        return "file rank or chunk range inconsistent with layout";
    /* The whole payload in one file (the shared layout) must have a
     * representable size; this bounds every offset and record size. */
    uint64_t size;
    if (eb_file_size(h->total_bytes, h->chunk_size, h->tag_size, 0, nchunks, &size))
        return "payload and tags overflow a 64-bit file offset";
    return NULL;
}

void eb_file_path(char *buf, size_t size, const char *prefix, eb_layout layout, uint64_t rank)
{
    int n = layout == EB_LAYOUT_SHARED
                ? snprintf(buf, size, "%s.shared.dat", prefix)
                : snprintf(buf, size, "%s.rank%06" PRIu64 ".dat", prefix, rank);
    if (n < 0 || (size_t)n >= size)
        eb_die("output path too long for prefix '%s'", prefix);
}

#define EB_IO_PIECE ((size_t)1 << 30)

void eb_write_full(MPI_File fh, MPI_Offset offset, const void *buf, size_t len, const char *path)
{
    const unsigned char *p = buf;
    while (len) {
        size_t piece = len < EB_IO_PIECE ? len : EB_IO_PIECE;
        MPI_Status st;
        int count = 0;
        char what[512];
        snprintf(what, sizeof what, "MPI_File_write_at(%s)", path);
        eb_mpi_check(MPI_File_write_at(fh, offset, p, (int)piece, MPI_BYTE, &st), what);
        eb_mpi_check(MPI_Get_count(&st, MPI_BYTE, &count), "MPI_Get_count");
        if (count <= 0)
            eb_die("short write to %s at offset %lld", path, (long long)offset);
        p += count;
        offset += count;
        len -= (size_t)count;
    }
}

void eb_read_full(MPI_File fh, MPI_Offset offset, void *buf, size_t len, const char *path)
{
    unsigned char *p = buf;
    while (len) {
        size_t piece = len < EB_IO_PIECE ? len : EB_IO_PIECE;
        MPI_Status st;
        int count = 0;
        char what[512];
        snprintf(what, sizeof what, "MPI_File_read_at(%s)", path);
        eb_mpi_check(MPI_File_read_at(fh, offset, p, (int)piece, MPI_BYTE, &st), what);
        eb_mpi_check(MPI_Get_count(&st, MPI_BYTE, &count), "MPI_Get_count");
        if (count <= 0)
            eb_die("short read from %s at offset %lld (file truncated?)", path, (long long)offset);
        p += count;
        offset += count;
        len -= (size_t)count;
    }
}

void *eb_xmalloc(size_t size, const char *what)
{
    void *p = malloc(size ? size : 1);
    if (!p)
        eb_die("out of memory allocating %zu bytes for %s", size, what);
    return p;
}
