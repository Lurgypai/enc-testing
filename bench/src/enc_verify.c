/* enc_verify: read back the files written by one enc_bench trial, open
 * every chunk (checking its tag), regenerate the expected plaintext, and
 * compare. Independent of the benchmark timing. See bench/README.md. */
#include "bench_common.h"

#include <getopt.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct vstate {
    enc_ctx *ctx;
    eb_header ref; /* header of the first file; all files must agree */
    uint64_t tag, rec, nchunks;
    uint64_t max_len; /* longest chunk: min(chunk_size, total_bytes) */
    uint64_t batch;
    unsigned char *recbuf, *outbuf, *expbuf;
    uint64_t checked, auth_fail, mismatch, reported, max_report;
} vstate;

static void usage(FILE *out)
{
    fprintf(out,
            "Usage: enc_verify --input PREFIX [options]\n"
            "  --input PREFIX              same value as enc_bench --output\n"
            "  --layout auto|shared|per-rank  (default auto: detect from file names)\n"
            "  --lib gcrypt|nettle         backend used to open chunks (default gcrypt)\n"
            "  --batch-chunks N            chunks read per MPI_File_read_at (default 16)\n"
            "  --max-report N              failures listed per rank (default 5)\n"
            "Environment: EW_KEY = hex key for encrypted files.\n"
            "Exit status: 0 if every chunk authenticates and matches, 1 otherwise.\n");
}

static void report(vstate *v, const char *what, uint64_t g, const char *path)
{
    if (v->reported++ < v->max_report)
        fprintf(stderr, "enc_verify: %s: chunk %" PRIu64 " in %s\n", what, g, path);
}

/* Check `count` chunk records starting at global chunk g0, whose first record
 * is record index rel0 within the file. */
static void check_range(vstate *v, MPI_File fh, const char *path, uint64_t rel0, uint64_t g0, uint64_t count)
{
    const uint64_t C = v->ref.chunk_size, T = v->tag, total = v->ref.total_bytes;
    for (uint64_t b0 = 0; b0 < count; b0 += v->batch) {
        const uint64_t nb = count - b0 < v->batch ? count - b0 : v->batch;
        uint64_t bytes = 0;
        for (uint64_t k = 0; k < nb; k++)
            bytes += eb_chunk_len(total, C, g0 + b0 + k) + T;
        /* Offsets and sizes are bounded by the validated file size. */
        eb_read_full(fh, (MPI_Offset)(EB_HEADER_SIZE + (rel0 + b0) * v->rec), v->recbuf, (size_t)bytes, path);
        for (uint64_t k = 0; k < nb; k++) {
            const uint64_t g = g0 + b0 + k;
            const uint64_t len = eb_chunk_len(total, C, g);
            const unsigned char *in = v->recbuf + k * v->rec;
            const unsigned char *plain = in;
            if (v->ctx) {
                unsigned char nonce[EB_NONCE_SIZE];
                eb_make_nonce(nonce, v->ref.trial, g);
                enc_status st = enc_ctx_open(v->ctx, nonce, EB_NONCE_SIZE, NULL, 0, in, len, in + len, T,
                                             v->outbuf, v->max_len);
                v->checked++;
                if (st == ENC_ERR_AUTHENTICATION) {
                    v->auth_fail++;
                    report(v, "authentication failure", g, path);
                    continue;
                }
                if (st != ENC_OK)
                    eb_die("enc_ctx_open(chunk %" PRIu64 ") failed: %s", g, eb_enc_status_name(st));
                plain = v->outbuf;
            } else {
                v->checked++;
            }
            eb_fill_plain(v->expbuf, g * C, len);
            if (memcmp(plain, v->expbuf, len)) {
                v->mismatch++;
                report(v, "plaintext mismatch", g, path);
            }
        }
    }
}

static void check_size(MPI_File fh, const char *path, uint64_t expected)
{
    MPI_Offset size = 0;
    eb_mpi_check(MPI_File_get_size(fh, &size), "MPI_File_get_size");
    if (size < 0 || (uint64_t)size != expected)
        eb_die("%s is %lld bytes; header implies %" PRIu64, path, (long long)size, expected);
}

static void read_header(MPI_File fh, const char *path, eb_header *h)
{
    unsigned char buf[EB_HEADER_SIZE];
    eb_read_full(fh, 0, buf, sizeof buf, path);
    const char *err = eb_header_decode(buf, h);
    if (err)
        eb_die("%s: %s", path, err);
}

static MPI_File open_ro(MPI_Comm comm, const char *path)
{
    MPI_File fh;
    char what[4200];
    snprintf(what, sizeof what, "MPI_File_open(%s, read-only)", path);
    eb_mpi_check(MPI_File_open(comm, path, MPI_MODE_RDONLY, MPI_INFO_NULL, &fh), what);
    return fh;
}

int main(int argc, char **argv)
{
    eb_prog = "enc_verify";
    eb_mpi_check(MPI_Init(&argc, &argv), "MPI_Init");
    eb_mpi_check(MPI_Comm_set_errhandler(MPI_COMM_WORLD, MPI_ERRORS_RETURN), "MPI_Comm_set_errhandler");
    int rank_i, nranks_i;
    eb_mpi_check(MPI_Comm_rank(MPI_COMM_WORLD, &rank_i), "MPI_Comm_rank");
    eb_mpi_check(MPI_Comm_size(MPI_COMM_WORLD, &nranks_i), "MPI_Comm_size");
    const uint64_t rank = (uint64_t)rank_i, nranks = (uint64_t)nranks_i;

    /* --- Options --------------------------------------------------------- */
    static const struct option opts[] = {
        {"input", required_argument, 0, 'i'},        {"layout", required_argument, 0, 'L'},
        {"lib", required_argument, 0, 'l'},          {"batch-chunks", required_argument, 0, 'b'},
        {"max-report", required_argument, 0, 'm'},   {"help", no_argument, 0, 'h'},
        {0, 0, 0, 0}};
    const char *input = NULL;
    int layout = -1; /* -1 = auto */
    enc_library lib = enc_lib_gcrypt;
    uint64_t batch = 16, max_report = 5;
    int c, bad = 0, help = 0;
    opterr = 0;
    while (!bad && (c = getopt_long(argc, argv, "", opts, NULL)) != -1) {
        switch (c) {
            case 'i': input = optarg; break;
            case 'L':
                if (!strcmp(optarg, "auto")) layout = -1;
                else {
                    eb_layout l;
                    bad = eb_parse_layout(optarg, &l);
                    layout = (int)l;
                }
                break;
            case 'l': bad = eb_parse_lib(optarg, &lib); break;
            case 'b': bad = eb_parse_u64(optarg, &batch) || !batch; break;
            case 'm': bad = eb_parse_u64(optarg, &max_report); break;
            case 'h': help = 1; break;
            default: bad = 1;
        }
    }
    if (help || bad || optind < argc || !input) {
        if (rank == 0) {
            if (!help)
                fprintf(stderr, "enc_verify: ERROR: invalid arguments (bad option/value or missing --input)\n");
            usage(help ? stdout : stderr);
        }
        MPI_Finalize();
        return help ? 0 : 2;
    }

    char shared_path[4096], rank0_path[4096];
    eb_file_path(shared_path, sizeof shared_path, input, EB_LAYOUT_SHARED, 0);
    eb_file_path(rank0_path, sizeof rank0_path, input, EB_LAYOUT_PER_RANK, 0);
    if (layout < 0) {
        if (rank == 0) {
            const int has_shared = access(shared_path, F_OK) == 0, has_rank = access(rank0_path, F_OK) == 0;
            if (has_shared && has_rank)
                eb_die("both %s and %s exist; pass --layout", shared_path, rank0_path);
            if (!has_shared && !has_rank)
                eb_die("neither %s nor %s exists", shared_path, rank0_path);
            layout = has_shared ? EB_LAYOUT_SHARED : EB_LAYOUT_PER_RANK;
        }
        eb_mpi_check(MPI_Bcast(&layout, 1, MPI_INT, 0, MPI_COMM_WORLD), "MPI_Bcast");
    }

    /* --- Reference header (shared file, or rank 0's file) -------------- */
    vstate v = {.batch = batch, .max_report = max_report};
    const char *ref_path = layout == EB_LAYOUT_SHARED ? shared_path : rank0_path;
    MPI_File fh = open_ro(layout == EB_LAYOUT_SHARED ? MPI_COMM_WORLD : MPI_COMM_SELF, ref_path);
    read_header(fh, ref_path, &v.ref);
    if (v.ref.layout != (uint32_t)layout)
        eb_die("%s: header layout is %s", ref_path, eb_layout_name((eb_layout)v.ref.layout));
    /* eb_header_decode has validated every field, including that the whole
     * payload with tags fits in an MPI_Offset, so the sums and products
     * below cannot overflow. Check the reference file's size before sizing
     * any buffer from its header. */
    v.tag = v.ref.tag_size;
    v.rec = v.ref.chunk_size + v.tag;
    v.nchunks = eb_num_chunks(v.ref.total_bytes, v.ref.chunk_size);
    v.max_len = v.ref.chunk_size < v.ref.total_bytes ? v.ref.chunk_size : v.ref.total_bytes;
    uint64_t ref_size, max_file_chunks;
    if (layout == EB_LAYOUT_SHARED) {
        max_file_chunks = v.nchunks;
    } else {
        if (v.ref.file_rank != 0)
            eb_die("%s: header names writer rank %" PRIu32 ", expected 0", ref_path, v.ref.file_rank);
        uint64_t f0, n0;
        eb_distribute(v.nchunks, v.ref.nranks, 0, &f0, &n0);
        if (v.ref.first_chunk != f0 || v.ref.num_chunks != n0)
            eb_die("%s: unexpected chunk range", ref_path);
        max_file_chunks = n0; /* rank 0 holds the largest per-rank range */
    }
    if (eb_file_size(v.ref.total_bytes, v.ref.chunk_size, v.tag, v.ref.first_chunk, v.ref.num_chunks, &ref_size))
        eb_die("%s: header sizes overflow", ref_path); /* unreachable after decode */
    check_size(fh, ref_path, ref_size);

    if (v.ref.suite != EB_SUITE_NONE) {
        enc_suite_info info;
        enc_status st = enc_query_suite(lib, eb_suite_to_enc((eb_suite)v.ref.suite), &info);
        if (st != ENC_OK)
            eb_die("suite %s unavailable with --lib %s (%s)", eb_suite_name((eb_suite)v.ref.suite),
                   eb_lib_name(lib), eb_enc_status_name(st));
        if (info.tag_size != v.tag || info.nonce_size != v.ref.nonce_size || info.key_size > EB_MAX_KEY_SIZE)
            eb_die("file tag/nonce size does not match suite %s", eb_suite_name((eb_suite)v.ref.suite));
        unsigned char key[EB_MAX_KEY_SIZE];
        const char *kerr = eb_load_key(key, info.key_size);
        int ok = kerr == NULL, all_ok = 0;
        eb_mpi_check(MPI_Allreduce(&ok, &all_ok, 1, MPI_INT, MPI_MIN, MPI_COMM_WORLD), "MPI_Allreduce");
        if (!all_ok) {
            if (kerr)
                fprintf(stderr, "enc_verify: rank %d: ERROR: %s\n", rank_i, kerr);
            eb_wipe(key, sizeof key);
            MPI_File_close(&fh);
            MPI_Finalize();
            return 2;
        }
        st = enc_ctx_create(lib, eb_suite_to_enc((eb_suite)v.ref.suite), key, info.key_size, &v.ctx);
        eb_wipe(key, sizeof key);
        eb_enc_check(st, "enc_ctx_create");
    }

    /* Buffers are bounded by the size-checked reference file: no file holds
     * more chunks than rank 0's (or the shared) file, a batch of two or more
     * chunks implies full chunks, and one chunk needs max_len + tag. */
    if (v.batch > max_file_chunks)
        v.batch = max_file_chunks ? max_file_chunks : 1;
    uint64_t recbuf_size;
    if (eb_mul_u64(v.batch, v.max_len + v.tag, &recbuf_size))
        eb_die("read buffer size overflows"); /* unreachable: bounded by the file size */
    v.recbuf = eb_xmalloc(eb_to_size(recbuf_size, "read buffer"), "read buffer");
    v.outbuf = eb_xmalloc(eb_to_size(v.max_len, "plaintext buffer"), "plaintext buffer");
    v.expbuf = eb_xmalloc(eb_to_size(v.max_len, "plaintext buffer"), "expected-plaintext buffer");
    uint64_t files = 0;

    if (layout == EB_LAYOUT_SHARED) {
        /* Header range and file size were checked above. */
        uint64_t first, count;
        eb_distribute(v.nchunks, nranks, rank, &first, &count);
        check_range(&v, fh, shared_path, first, first, count);
        eb_mpi_check(MPI_File_close(&fh), "MPI_File_close");
        files = rank == 0;
    } else {
        eb_mpi_check(MPI_File_close(&fh), "MPI_File_close");
        for (uint64_t f = rank; f < v.ref.nranks; f += nranks) {
            char path[4096];
            eb_file_path(path, sizeof path, input, EB_LAYOUT_PER_RANK, f);
            fh = open_ro(MPI_COMM_SELF, path);
            eb_header h;
            read_header(fh, path, &h);
            uint64_t first, count;
            eb_distribute(v.nchunks, v.ref.nranks, f, &first, &count);
            if (h.suite != v.ref.suite || h.layout != v.ref.layout || h.tag_size != v.ref.tag_size ||
                h.trial != v.ref.trial || h.nranks != v.ref.nranks || h.total_bytes != v.ref.total_bytes ||
                h.chunk_size != v.ref.chunk_size)
                eb_die("%s: header does not match %s (files from different runs or trials?)", path, rank0_path);
            if (h.file_rank != f || h.first_chunk != first || h.num_chunks != count)
                eb_die("%s: unexpected file rank or chunk range", path);
            uint64_t fsize;
            if (eb_file_size(v.ref.total_bytes, v.ref.chunk_size, v.tag, first, count, &fsize))
                eb_die("%s: header sizes overflow", path); /* unreachable after decode */
            check_size(fh, path, fsize);
            check_range(&v, fh, path, 0, first, count);
            eb_mpi_check(MPI_File_close(&fh), "MPI_File_close");
            files++;
        }
    }

    uint64_t local[4] = {files, v.checked, v.auth_fail, v.mismatch}, global[4];
    eb_mpi_check(MPI_Allreduce(local, global, 4, MPI_UINT64_T, MPI_SUM, MPI_COMM_WORLD), "MPI_Allreduce");
    const int pass = global[2] == 0 && global[3] == 0 && global[1] == v.nchunks;
    if (rank == 0) {
        printf("enc_verify: input=%s layout=%s suite=%s lib=%s trial=%u writer_ranks=%u verify_ranks=%" PRIu64 "\n",
               input, eb_layout_name((eb_layout)layout), eb_suite_name((eb_suite)v.ref.suite),
               v.ref.suite == EB_SUITE_NONE ? "n/a" : eb_lib_name(lib), v.ref.trial, v.ref.nranks, nranks);
        printf("  files=%" PRIu64 " chunks_expected=%" PRIu64 " chunks_checked=%" PRIu64 " auth_failures=%" PRIu64
               " mismatches=%" PRIu64 "\n",
               global[0], v.nchunks, global[1], global[2], global[3]);
        printf("  result: %s\n", pass ? "PASS" : "FAIL");
        if (fflush(stdout) || ferror(stdout))
            eb_die("writing the result to stdout failed");
    }

    enc_ctx_destroy(v.ctx);
    free(v.recbuf);
    free(v.outbuf);
    free(v.expbuf);
    eb_mpi_check(MPI_Finalize(), "MPI_Finalize");
    return pass ? 0 : 1;
}
