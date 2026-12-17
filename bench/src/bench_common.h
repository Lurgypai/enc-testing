/* Shared helpers for enc_bench and enc_verify. See bench/README.md for the
 * on-disk format, nonce scheme, and timing definitions. */
#pragma once

#include <stddef.h>
#include <stdint.h>

#include <mpi.h>

#include "enc_context.h"

#define EB_MAGIC "ENCBNCH1" /* 8 bytes, no terminator on disk */
#define EB_FORMAT_VERSION 1u
#define EB_HEADER_SIZE 128u
#define EB_NONCE_SIZE 12u
#define EB_FILE_RANK_SHARED UINT32_MAX
#define EB_MAX_KEY_SIZE 64u
#define EB_MAX_TAG_SIZE 64u

typedef enum eb_suite {
    EB_SUITE_NONE = 0,
    EB_SUITE_AES_256_GCM = 1,
    EB_SUITE_CHACHA20_POLY1305 = 2
} eb_suite;

typedef enum eb_layout {
    EB_LAYOUT_SHARED = 0,
    EB_LAYOUT_PER_RANK = 1
} eb_layout;

typedef struct eb_header {
    uint32_t version;
    uint32_t header_size;
    uint32_t suite;      /* eb_suite */
    uint32_t layout;     /* eb_layout */
    uint32_t tag_size;   /* 0 for EB_SUITE_NONE */
    uint32_t nonce_size; /* 0 for EB_SUITE_NONE */
    uint32_t trial;      /* global trial index (warmups included) */
    uint32_t nranks;     /* writer rank count */
    uint32_t file_rank;  /* writer rank for per-rank files, EB_FILE_RANK_SHARED otherwise */
    uint64_t total_bytes; /* global plaintext payload */
    uint64_t chunk_size;
    uint64_t first_chunk; /* global index of the first chunk record in this file */
    uint64_t num_chunks;  /* chunk records in this file */
} eb_header;

/* Program name used in error messages. Set once at startup. */
extern const char *eb_prog;

/* Print "<prog>: rank N: ERROR: ..." to stderr and MPI_Abort. */
void eb_die(const char *fmt, ...) __attribute__((format(printf, 1, 2), noreturn));
void eb_mpi_check(int rc, const char *what);
void eb_enc_check(enc_status status, const char *what);
const char *eb_enc_status_name(enc_status status);

/* "123", "4K", "5Mi", "1GiB" ... K/M/G/T are powers of 1000, Ki/Mi/Gi/Ti
 * powers of 1024. Returns 0 on success. */
int eb_parse_size(const char *text, uint64_t *out);
int eb_parse_u64(const char *text, uint64_t *out);

int eb_parse_suite(const char *text, eb_suite *out);
const char *eb_suite_name(eb_suite suite);
enc_suite eb_suite_to_enc(eb_suite suite);
int eb_parse_lib(const char *text, enc_library *out);
const char *eb_lib_name(enc_library lib);
int eb_parse_layout(const char *text, eb_layout *out);
const char *eb_layout_name(eb_layout layout);

/* Decode EW_KEY into key (exactly key_size bytes). Returns NULL on success or
 * a static error message. Never includes key material in the message. */
const char *eb_load_key(unsigned char *key, size_t key_size);
void eb_wipe(void *buf, size_t len);

/* Deterministic plaintext: byte at global offset o is byte (o % 8) (little
 * endian) of splitmix64(o / 8). */
void eb_fill_plain(unsigned char *buf, uint64_t offset, size_t len);

/* nonce = trial (u32 big endian) || global chunk index (u64 big endian). */
void eb_make_nonce(unsigned char nonce[EB_NONCE_SIZE], uint32_t trial, uint64_t chunk);

/* Contiguous block distribution of n items over p ranks; the first n % p
 * ranks get one extra item. */
void eb_distribute(uint64_t n, uint64_t p, uint64_t r, uint64_t *first, uint64_t *count);

uint64_t eb_num_chunks(uint64_t total, uint64_t chunk);
/* Requires index < eb_num_chunks(total, chunk). */
uint64_t eb_chunk_len(uint64_t total, uint64_t chunk, uint64_t index);

/* Plaintext bytes in chunks [first, first + count). Requires
 * first + count <= eb_num_chunks(total, chunk). No overflow is possible. */
uint64_t eb_range_plain(uint64_t total, uint64_t chunk, uint64_t first, uint64_t count);

/* Size of a file holding chunk records [first, first + count):
 * EB_HEADER_SIZE + plaintext bytes + count * tag. Requires the same range
 * precondition as eb_range_plain. Returns -1 if the size overflows or does
 * not fit in a non-negative MPI_Offset, which also bounds every record
 * offset inside the file. */
int eb_file_size(uint64_t total, uint64_t chunk, uint64_t tag, uint64_t first, uint64_t count, uint64_t *out);

/* Checked arithmetic: return -1 on overflow. */
int eb_mul_u64(uint64_t a, uint64_t b, uint64_t *out);
int eb_add_u64(uint64_t a, uint64_t b, uint64_t *out);
/* Convert to size_t / MPI_Offset, dying with `what` in the message if the
 * value does not fit. */
size_t eb_to_size(uint64_t v, const char *what);
MPI_Offset eb_to_offset(uint64_t v, const char *what);

void eb_header_encode(const eb_header *h, unsigned char out[EB_HEADER_SIZE]);
/* Returns NULL on success or a static error message. */
const char *eb_header_decode(const unsigned char in[EB_HEADER_SIZE], eb_header *h);

/* "<prefix>.shared.dat" or "<prefix>.rank<NNNNNN>.dat". Dies if too long. */
void eb_file_path(char *buf, size_t size, const char *prefix, eb_layout layout, uint64_t rank);

/* Write/read exactly len bytes at offset, in pieces of at most 1 GiB. */
void eb_write_full(MPI_File fh, MPI_Offset offset, const void *buf, size_t len, const char *path);
void eb_read_full(MPI_File fh, MPI_Offset offset, void *buf, size_t len, const char *path);

void *eb_xmalloc(size_t size, const char *what);
