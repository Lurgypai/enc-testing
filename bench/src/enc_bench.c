/* enc_bench: raw enc_wrapper encryption + MPI-IO write benchmark.
 * One thread per rank. See bench/README.md. */
#include "bench_common.h"

#include <errno.h>
#include <getopt.h>
#include <stdarg.h>
#include <inttypes.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifndef ENC_BENCH_REVISION
#define ENC_BENCH_REVISION "unknown"
#endif
#ifndef ENC_WRAPPER_REVISION
#define ENC_WRAPPER_REVISION "unknown"
#endif

enum { MODE_IO, MODE_COMPUTE };

typedef struct config {
    int mode;
    eb_suite suite;
    enc_library lib;
    eb_layout layout;
    uint64_t total_bytes;
    uint64_t chunk_size;
    uint64_t batch_chunks; /* 0 = all of the rank's chunks */
    int sync;
    uint64_t trials;
    uint64_t warmup;
    const char *output;
    const char *results;
} config;

/* Per-rank, per-trial measurements gathered to rank 0. */
enum { T_ENC, T_OPEN, T_WRITE, T_SYNC, T_CLOSE, T_IO, T_TOTAL, T_COUNT };
enum { C_CHUNKS, C_PLAIN, C_WRITTEN, C_COUNT };
static const char *const t_names[T_COUNT] = {"enc_s", "open_s", "write_s", "sync_s",
                                              "close_s", "io_s", "total_s"};

static void usage(FILE *out)
{
    fprintf(out,
            "Usage: enc_bench [options]\n"
            "  --mode io|compute          io: encrypt + MPI-IO write (default); compute: encrypt only\n"
            "  --suite none|aes-256-gcm|chacha20-poly1305   (default aes-256-gcm)\n"
            "  --lib gcrypt|nettle        (default gcrypt; ignored for none)\n"
            "  --total-bytes SIZE         global plaintext payload (required); K/M/G/T = 1000^n,\n"
            "                             Ki/Mi/Gi/Ti = 1024^n, optional trailing B\n"
            "  --chunk-size SIZE          (default 1Mi)\n"
            "  --layout shared|per-rank   (default shared)\n"
            "  --output PREFIX            file prefix (default ./enc_bench_out)\n"
            "  --results PATH             results TSV (default PREFIX.results.tsv)\n"
            "  --batch-chunks N           chunks per encrypt+write batch (default: all)\n"
            "  --sync                     include MPI_File_sync in I/O time\n"
            "  --trials N                 measured trials (default 1)\n"
            "  --warmup N                 warmup trials before them (default 0)\n"
            "Environment: EW_KEY = hex key (64 hex chars) for encrypted suites.\n");
}

static int parse_args(int argc, char **argv, config *cfg, const char **err)
{
    static char msg[256];
    static const struct option opts[] = {
        {"mode", required_argument, 0, 'm'},       {"suite", required_argument, 0, 's'},
        {"lib", required_argument, 0, 'l'},        {"total-bytes", required_argument, 0, 'n'},
        {"chunk-size", required_argument, 0, 'c'}, {"layout", required_argument, 0, 'L'},
        {"output", required_argument, 0, 'o'},     {"results", required_argument, 0, 'r'},
        {"batch-chunks", required_argument, 0, 'b'}, {"sync", no_argument, 0, 'S'},
        {"trials", required_argument, 0, 't'},     {"warmup", required_argument, 0, 'w'},
        {"help", no_argument, 0, 'h'},             {0, 0, 0, 0}};
    *cfg = (config){.mode = MODE_IO, .suite = EB_SUITE_AES_256_GCM, .lib = enc_lib_gcrypt,
                    .layout = EB_LAYOUT_SHARED, .chunk_size = 1u << 20, .trials = 1,
                    .output = "./enc_bench_out"};
    int have_total = 0, c, idx = 0;
    opterr = 0;
    while ((c = getopt_long(argc, argv, "", opts, &idx)) != -1) {
        int bad = 0;
        switch (c) {
            case 'm':
                if (!strcmp(optarg, "io")) cfg->mode = MODE_IO;
                else if (!strcmp(optarg, "compute")) cfg->mode = MODE_COMPUTE;
                else bad = 1;
                break;
            case 's': bad = eb_parse_suite(optarg, &cfg->suite); break;
            case 'l': bad = eb_parse_lib(optarg, &cfg->lib); break;
            case 'n': bad = eb_parse_size(optarg, &cfg->total_bytes); have_total = !bad; break;
            case 'c': bad = eb_parse_size(optarg, &cfg->chunk_size) || !cfg->chunk_size; break;
            case 'L': bad = eb_parse_layout(optarg, &cfg->layout); break;
            case 'o': cfg->output = optarg; break;
            case 'r': cfg->results = optarg; break;
            case 'b': bad = eb_parse_u64(optarg, &cfg->batch_chunks) || !cfg->batch_chunks; break;
            case 'S': cfg->sync = 1; break;
            case 't': bad = eb_parse_u64(optarg, &cfg->trials) || !cfg->trials; break;
            case 'w': bad = eb_parse_u64(optarg, &cfg->warmup); break;
            case 'h': return 1;
            default:
                snprintf(msg, sizeof msg, "unknown or incomplete option '%s'", argv[optind - 1]);
                *err = msg;
                return -1;
        }
        if (bad) {
            snprintf(msg, sizeof msg, "invalid value '%s' for --%s", optarg, opts[idx].name);
            *err = msg;
            return -1;
        }
    }
    if (optind < argc) {
        snprintf(msg, sizeof msg, "unexpected argument '%s'", argv[optind]);
        *err = msg;
        return -1;
    }
    if (!have_total) {
        *err = "--total-bytes is required";
        return -1;
    }
    /* The trial index (warmups included) is the 32-bit nonce prefix, so
     * warmup + trials must not exceed UINT32_MAX. Checked without overflow. */
    if (cfg->trials > UINT32_MAX || cfg->warmup > UINT32_MAX - cfg->trials) {
        snprintf(msg, sizeof msg, "--trials + --warmup must be at most %" PRIu32 " (32-bit nonce trial field)",
                 UINT32_MAX);
        *err = msg;
        return -1;
    }
    return 0;
}

/* Canonical form of a path for comparison: realpath() if the file exists,
 * otherwise realpath(dirname) + "/" + basename, otherwise the path itself.
 * A dangling symlink (fopen would create its target) is followed first. */
static void canonical_path(const char *path, char *out, size_t size)
{
    char cur[PATH_MAX], tmp[PATH_MAX];
    snprintf(cur, sizeof cur, "%s", path);
    for (int hops = 0; hops < 40; hops++) {
        struct stat lst;
        if (realpath(cur, tmp) || lstat(cur, &lst) || !S_ISLNK(lst.st_mode))
            break;
        char target[PATH_MAX];
        const ssize_t n = readlink(cur, target, sizeof target - 1);
        if (n <= 0)
            break;
        target[n] = '\0';
        const char *slash = strrchr(cur, '/');
        if (target[0] == '/' || !slash)
            snprintf(cur, sizeof cur, "%s", target);
        else if (snprintf(tmp, sizeof tmp, "%.*s/%s", (int)(slash - cur), cur, target) < (int)sizeof tmp)
            snprintf(cur, sizeof cur, "%s", tmp);
        else
            break;
    }
    if (realpath(cur, tmp)) {
        snprintf(out, size, "%s", tmp);
        return;
    }
    const char *slash = strrchr(cur, '/');
    char dir[PATH_MAX];
    const char *base = slash ? slash + 1 : cur;
    if (!slash)
        snprintf(dir, sizeof dir, ".");
    else if (slash == cur)
        snprintf(dir, sizeof dir, "/");
    else
        snprintf(dir, sizeof dir, "%.*s", (int)(slash - cur), cur);
    if (*base && realpath(dir, tmp))
        snprintf(out, size, "%s/%s", strcmp(tmp, "/") ? tmp : "", base);
    else
        snprintf(out, size, "%s", cur);
}

/* Rank 0, io mode: does --results name a data file this run writes? Checks
 * the exact strings, canonical paths, and (if both exist) device/inode. */
static int results_collides(const config *cfg, uint64_t nranks)
{
    char rcanon[2 * PATH_MAX], dpath[4096], dcanon[2 * PATH_MAX];
    struct stat rst;
    const int rexists = stat(cfg->results, &rst) == 0;
    canonical_path(cfg->results, rcanon, sizeof rcanon);
    const uint64_t nfiles = cfg->layout == EB_LAYOUT_SHARED ? 1 : nranks;
    for (uint64_t r = 0; r < nfiles; r++) {
        eb_file_path(dpath, sizeof dpath, cfg->output, cfg->layout, r);
        struct stat dst;
        int same = !strcmp(dpath, cfg->results);
        if (!same) {
            canonical_path(dpath, dcanon, sizeof dcanon);
            same = !strcmp(dcanon, rcanon);
        }
        if (!same && rexists && stat(dpath, &dst) == 0)
            same = dst.st_dev == rst.st_dev && dst.st_ino == rst.st_ino;
        if (same) {
            fprintf(stderr, "enc_bench: ERROR: --results %s is the same file as data file %s\n", cfg->results,
                    dpath);
            return 1;
        }
    }
    return 0;
}

/* Results-file writes: any failure (including a full disk detected at
 * fflush/fclose) aborts the run. */
static void rf_check(int failed, FILE *rf, const char *path, const char *what)
{
    if (failed || ferror(rf))
        eb_die("writing results file %s failed (%s): %s", path, what, strerror(errno ? errno : EIO));
}

static void rf_printf(FILE *rf, const char *path, const char *fmt, ...) __attribute__((format(printf, 3, 4)));
static void rf_printf(FILE *rf, const char *path, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    errno = 0;
    const int n = vfprintf(rf, fmt, ap);
    va_end(ap);
    rf_check(n < 0, rf, path, "write");
}

static void rf_flush(FILE *rf, const char *path)
{
    errno = 0;
    rf_check(fflush(rf) != 0, rf, path, "fflush");
}

typedef struct stats {
    double min, max, sum;
    uint64_t n;
} stats;

static void stats_add(stats *s, double v)
{
    if (!s->n || v < s->min) s->min = v;
    if (!s->n || v > s->max) s->max = v;
    s->sum += v;
    s->n++;
}

int main(int argc, char **argv)
{
    eb_prog = "enc_bench";
    eb_mpi_check(MPI_Init(&argc, &argv), "MPI_Init");
    eb_mpi_check(MPI_Comm_set_errhandler(MPI_COMM_WORLD, MPI_ERRORS_RETURN), "MPI_Comm_set_errhandler");
    int rank_i, nranks_i;
    eb_mpi_check(MPI_Comm_rank(MPI_COMM_WORLD, &rank_i), "MPI_Comm_rank");
    eb_mpi_check(MPI_Comm_size(MPI_COMM_WORLD, &nranks_i), "MPI_Comm_size");
    const uint64_t rank = (uint64_t)rank_i, nranks = (uint64_t)nranks_i;

    /* --- Configuration (identical on every rank) ------------------------ */
    config cfg;
    const char *err = NULL;
    int prc = parse_args(argc, argv, &cfg, &err);
    if (prc) {
        if (rank == 0) {
            if (prc < 0)
                fprintf(stderr, "enc_bench: ERROR: %s\n", err);
            usage(prc < 0 ? stderr : stdout);
        }
        MPI_Finalize();
        return prc < 0 ? 2 : 0;
    }
    char results_buf[4096];
    if (!cfg.results) {
        if (snprintf(results_buf, sizeof results_buf, "%s.results.tsv", cfg.output) >= (int)sizeof results_buf)
            eb_die("--output prefix too long");
        cfg.results = results_buf;
    }

    const int encrypted = cfg.suite != EB_SUITE_NONE;
    enc_suite_info info = {0};
    if (encrypted) {
        enc_status st = enc_query_suite(cfg.lib, eb_suite_to_enc(cfg.suite), &info);
        if (st != ENC_OK) {
            if (rank == 0)
                fprintf(stderr, "enc_bench: ERROR: suite %s is not available with --lib %s (%s)\n",
                        eb_suite_name(cfg.suite), eb_lib_name(cfg.lib), eb_enc_status_name(st));
            MPI_Finalize();
            return 2;
        }
        if (info.nonce_size != EB_NONCE_SIZE || info.key_size > EB_MAX_KEY_SIZE || !info.tag_size)
            eb_die("unexpected suite parameters (nonce %zu, key %zu, tag %zu)", info.nonce_size,
                   info.key_size, info.tag_size);
    }
    const uint64_t tag = info.tag_size;

    /* Size limits and the results path are checked on every rank or agreed
     * collectively, so a bad configuration exits 2 everywhere without an
     * abort. The whole payload with its tags and header (the shared file)
     * must fit in an MPI_Offset; that bounds every record size, buffer
     * size, and file offset computed below. */
    {
        uint64_t size;
        if (eb_file_size(cfg.total_bytes, cfg.chunk_size, tag, 0, eb_num_chunks(cfg.total_bytes, cfg.chunk_size),
                         &size)) {
            if (rank == 0)
                fprintf(stderr,
                        "enc_bench: ERROR: --total-bytes %" PRIu64 " with --chunk-size %" PRIu64
                        " and %" PRIu64 "-byte tags overflows a 64-bit file offset\n",
                        cfg.total_bytes, cfg.chunk_size, tag);
            MPI_Finalize();
            return 2;
        }
        int collide = 0;
        if (rank == 0 && cfg.mode == MODE_IO)
            collide = results_collides(&cfg, nranks);
        eb_mpi_check(MPI_Bcast(&collide, 1, MPI_INT, 0, MPI_COMM_WORLD), "MPI_Bcast");
        if (collide) {
            MPI_Finalize();
            return 2;
        }
    }

    /* Key: decoded on every rank, checked collectively so a missing key gives
     * one clear message and a clean non-zero exit. */
    enc_ctx *ctx = NULL;
    if (encrypted) {
        unsigned char key[EB_MAX_KEY_SIZE];
        const char *kerr = eb_load_key(key, info.key_size);
        int ok = kerr == NULL, all_ok = 0;
        eb_mpi_check(MPI_Allreduce(&ok, &all_ok, 1, MPI_INT, MPI_MIN, MPI_COMM_WORLD), "MPI_Allreduce");
        if (!all_ok) {
            if (kerr)
                fprintf(stderr, "enc_bench: rank %d: ERROR: %s\n", rank_i, kerr);
            eb_wipe(key, sizeof key);
            MPI_Finalize();
            return 2;
        }
        enc_status st = enc_ctx_create(cfg.lib, eb_suite_to_enc(cfg.suite), key, info.key_size, &ctx);
        eb_wipe(key, sizeof key);
        eb_enc_check(st, "enc_ctx_create");
    }

    /* --- Work distribution ---------------------------------------------- */
    /* All products below are bounded by the file size validated above. */
    const uint64_t nchunks = eb_num_chunks(cfg.total_bytes, cfg.chunk_size);
    uint64_t first, count;
    eb_distribute(nchunks, nranks, rank, &first, &count);
    const uint64_t plain_off = count ? first * cfg.chunk_size : 0;
    const uint64_t plain_bytes = eb_range_plain(cfg.total_bytes, cfg.chunk_size, first, count);
    const uint64_t batch = cfg.batch_chunks && cfg.batch_chunks < count ? cfg.batch_chunks : (count ? count : 1);
    const uint64_t rec = cfg.chunk_size + tag; /* record stride in the file and staging buffer */
    const int writes_header = cfg.mode == MODE_IO && (cfg.layout == EB_LAYOUT_PER_RANK || rank == 0);
    uint64_t rank_file_size; /* header + this rank's records */
    if (eb_file_size(cfg.total_bytes, cfg.chunk_size, tag, first, count, &rank_file_size))
        eb_die("internal error: rank file size overflow");
    const uint64_t written = cfg.mode == MODE_IO ? rank_file_size - (writes_header ? 0 : EB_HEADER_SIZE) : 0;
    /* File offset of this rank's first record. */
    const uint64_t file_first = cfg.layout == EB_LAYOUT_SHARED ? first : 0;
    /* Expected size of the file this rank checks after the last trial. */
    uint64_t expect_size = 0;
    if (eb_file_size(cfg.total_bytes, cfg.chunk_size, tag, cfg.layout == EB_LAYOUT_SHARED ? 0 : first,
                     cfg.layout == EB_LAYOUT_SHARED ? nchunks : count, &expect_size))
        eb_die("internal error: file size overflow");

    /* --- Buffers (allocated and filled before any timing) ---------------- */
    unsigned char *plain = eb_xmalloc(eb_to_size(plain_bytes, "plaintext buffer"), "plaintext");
    eb_fill_plain(plain, plain_off, plain_bytes);
    unsigned char *staging = NULL;
    size_t staging_size = 0;
    if (encrypted) {
        /* A batch of two or more chunks implies full chunks (chunk_size <
         * total_bytes), so the largest batch needs batch * rec bytes; a
         * single-chunk batch needs only min(chunk, total) + tag. */
        const uint64_t max_len = cfg.chunk_size < cfg.total_bytes ? cfg.chunk_size : cfg.total_bytes;
        uint64_t need;
        if (eb_mul_u64(batch, max_len + tag, &need))
            eb_die("staging buffer size overflows (--batch-chunks %" PRIu64 ")", cfg.batch_chunks);
        staging_size = eb_to_size(need, "staging buffer");
        staging = eb_xmalloc(staging_size, "staging buffer");
        memset(staging, 0, staging_size); /* fault pages in before timing */
    }

    char path[4096];
    eb_file_path(path, sizeof path, cfg.output, cfg.layout, rank);

    /* --- Results file header (rank 0) ------------------------------------ */
    FILE *rf = NULL;
    const uint64_t ntrials = cfg.warmup + cfg.trials;
    double *all_t = NULL;
    uint64_t *all_c = NULL;
    stats st_phase[T_COUNT] = {0};
    stats st_tput_total = {0}, st_tput_enc = {0}, st_tput_io = {0};
    if (rank == 0) {
        rf = fopen(cfg.results, "w");
        if (!rf)
            eb_die("cannot open results file %s: %s", cfg.results, strerror(errno));
        char host[256] = "unknown", mpiver[MPI_MAX_LIBRARY_VERSION_STRING] = "unknown";
        if (gethostname(host, sizeof host - 1))
            snprintf(host, sizeof host, "unknown");
        int len = 0;
        if (MPI_Get_library_version(mpiver, &len) != MPI_SUCCESS)
            snprintf(mpiver, sizeof mpiver, "unknown");
        char *nl = strchr(mpiver, '\n');
        if (nl) *nl = '\0';
        char date[64] = "unknown";
        time_t now = time(NULL);
        struct tm tm_utc;
        if (now == (time_t)-1 || !gmtime_r(&now, &tm_utc) ||
            !strftime(date, sizeof date, "%Y-%m-%dT%H:%M:%SZ", &tm_utc))
            snprintf(date, sizeof date, "unknown");
        rf_printf(rf, cfg.results, "# enc_bench results\n");
        rf_printf(rf, cfg.results, "# date=%s\n# host_rank0=%s\n# mpi_library=%s\n", date, host, mpiver);
        rf_printf(rf, cfg.results, "# enc_bench_revision=%s\n# enc_wrapper_revision=%s\n", ENC_BENCH_REVISION, ENC_WRAPPER_REVISION);
        rf_printf(rf, cfg.results, "# mode=%s\n# suite=%s\n# lib=%s\n", cfg.mode == MODE_IO ? "io" : "compute",
                eb_suite_name(cfg.suite), encrypted ? eb_lib_name(cfg.lib) : "n/a");
        rf_printf(rf, cfg.results, "# ranks=%" PRIu64 "\n# threads_per_rank=1\n# total_bytes=%" PRIu64 "\n# chunk_size=%" PRIu64
                    "\n# num_chunks=%" PRIu64 "\n",
                nranks, cfg.total_bytes, cfg.chunk_size, nchunks);
        rf_printf(rf, cfg.results, "# tag_size=%" PRIu64 "\n# nonce_size=%u\n# header_size=%u\n", tag,
                encrypted ? EB_NONCE_SIZE : 0u, cfg.mode == MODE_IO ? EB_HEADER_SIZE : 0u);
        rf_printf(rf, cfg.results, "# layout=%s\n# output_prefix=%s\n# files=%s\n",
                cfg.mode == MODE_IO ? eb_layout_name(cfg.layout) : "n/a", cfg.mode == MODE_IO ? cfg.output : "n/a",
                cfg.mode != MODE_IO ? "none"
                : cfg.layout == EB_LAYOUT_SHARED ? "PREFIX.shared.dat" : "PREFIX.rankNNNNNN.dat");
        if (cfg.batch_chunks)
            rf_printf(rf, cfg.results, "# batch_chunks=%" PRIu64 "\n", cfg.batch_chunks);
        else
            rf_printf(rf, cfg.results, "# batch_chunks=all\n");
        rf_printf(rf, cfg.results, "# sync=%s\n# trials=%" PRIu64 "\n# warmup=%" PRIu64 "\n", cfg.sync ? "on" : "off",
                cfg.trials, cfg.warmup);
        rf_printf(rf, cfg.results, "# nonce=trial_u32_be||global_chunk_u64_be\n# io_api=MPI_File_write_at (independent)\n");
        rf_printf(rf, cfg.results, "trial\twarmup\trank\tchunks\tplain_bytes\tbytes_written");
        for (int i = 0; i < T_COUNT; i++)
            rf_printf(rf, cfg.results, "\t%s", t_names[i]);
        rf_printf(rf, cfg.results, "\n");
        rf_flush(rf, cfg.results);
        all_t = eb_xmalloc(nranks * T_COUNT * sizeof *all_t, "gather buffer");
        all_c = eb_xmalloc(nranks * C_COUNT * sizeof *all_c, "gather buffer");
    }

    unsigned char hdr[EB_HEADER_SIZE];
    eb_header h = {
        .version = EB_FORMAT_VERSION, .header_size = EB_HEADER_SIZE, .suite = (uint32_t)cfg.suite,
        .layout = (uint32_t)cfg.layout, .tag_size = (uint32_t)tag,
        .nonce_size = encrypted ? EB_NONCE_SIZE : 0, .nranks = (uint32_t)nranks,
        .file_rank = cfg.layout == EB_LAYOUT_SHARED ? EB_FILE_RANK_SHARED : (uint32_t)rank,
        .total_bytes = cfg.total_bytes, .chunk_size = cfg.chunk_size,
        .first_chunk = cfg.layout == EB_LAYOUT_SHARED ? 0 : first,
        .num_chunks = cfg.layout == EB_LAYOUT_SHARED ? nchunks : count};
    MPI_Comm io_comm = cfg.layout == EB_LAYOUT_SHARED ? MPI_COMM_WORLD : MPI_COMM_SELF;

    /* --- Trials ----------------------------------------------------------- */
    for (uint64_t trial = 0; trial < ntrials; trial++) {
        const uint32_t trial32 = (uint32_t)trial;
        h.trial = trial32;
        eb_header_encode(&h, hdr);

        /* Untimed: remove the previous trial's (or run's) file so each trial
         * creates a fresh file. A missing file is not an error; any other
         * failure is, because a surviving file could keep stale bytes. The
         * timed open below also uses MPI_MODE_EXCL, so it fails instead of
         * reusing a file that still exists. */
        if (cfg.mode == MODE_IO && (cfg.layout == EB_LAYOUT_PER_RANK || rank == 0)) {
            const int rc = MPI_File_delete(path, MPI_INFO_NULL);
            int cls = MPI_SUCCESS;
            if (rc != MPI_SUCCESS && MPI_Error_class(rc, &cls) != MPI_SUCCESS)
                cls = MPI_ERR_OTHER;
            if (rc != MPI_SUCCESS && cls != MPI_ERR_NO_SUCH_FILE) {
                char what[4200];
                snprintf(what, sizeof what, "MPI_File_delete(%s) of the previous output", path);
                eb_mpi_check(rc, what);
            }
        }

        double t[T_COUNT] = {0};
        eb_mpi_check(MPI_Barrier(MPI_COMM_WORLD), "MPI_Barrier");
        const double t_start = MPI_Wtime();
        MPI_File fh = MPI_FILE_NULL;
        if (cfg.mode == MODE_IO) {
            double a = MPI_Wtime();
            char what[4200];
            snprintf(what, sizeof what, "MPI_File_open(%s, create exclusive)", path);
            eb_mpi_check(MPI_File_open(io_comm, path, MPI_MODE_CREATE | MPI_MODE_EXCL | MPI_MODE_WRONLY,
                                       MPI_INFO_NULL, &fh),
                         what);
            t[T_OPEN] = MPI_Wtime() - a;
            if (writes_header) {
                a = MPI_Wtime();
                eb_write_full(fh, 0, hdr, EB_HEADER_SIZE, path);
                t[T_WRITE] += MPI_Wtime() - a;
            }
        }
        for (uint64_t b0 = 0; b0 < count; b0 += batch) {
            const uint64_t nb = count - b0 < batch ? count - b0 : batch;
            uint64_t bytes = 0;
            const unsigned char *src;
            if (encrypted) {
                const double a = MPI_Wtime();
                for (uint64_t k = 0; k < nb; k++) {
                    const uint64_t g = first + b0 + k;
                    const uint64_t len = eb_chunk_len(cfg.total_bytes, cfg.chunk_size, g);
                    unsigned char nonce[EB_NONCE_SIZE];
                    eb_make_nonce(nonce, trial32, g);
                    unsigned char *out = staging + k * rec;
                    enc_status st = enc_ctx_seal(ctx, nonce, EB_NONCE_SIZE, NULL, 0,
                                                 plain + (b0 + k) * cfg.chunk_size, len, out, len,
                                                 out + len, tag);
                    if (st != ENC_OK)
                        eb_die("enc_ctx_seal(chunk %" PRIu64 ") failed: %s", g, eb_enc_status_name(st));
                    bytes += len + tag;
                }
                t[T_ENC] += MPI_Wtime() - a;
                src = staging;
            } else {
                for (uint64_t k = 0; k < nb; k++)
                    bytes += eb_chunk_len(cfg.total_bytes, cfg.chunk_size, first + b0 + k);
                src = plain + b0 * cfg.chunk_size;
            }
            if (cfg.mode == MODE_IO) {
                const double a = MPI_Wtime();
                eb_write_full(fh, (MPI_Offset)(EB_HEADER_SIZE + (file_first + b0) * rec), src, (size_t)bytes, path);
                t[T_WRITE] += MPI_Wtime() - a;
            }
        }
        if (cfg.mode == MODE_IO) {
            double a;
            if (cfg.sync) {
                a = MPI_Wtime();
                eb_mpi_check(MPI_File_sync(fh), "MPI_File_sync");
                t[T_SYNC] = MPI_Wtime() - a;
            }
            a = MPI_Wtime();
            eb_mpi_check(MPI_File_close(&fh), "MPI_File_close");
            t[T_CLOSE] = MPI_Wtime() - a;
        }
        t[T_TOTAL] = MPI_Wtime() - t_start;
        t[T_IO] = t[T_OPEN] + t[T_WRITE] + t[T_SYNC] + t[T_CLOSE];
        eb_mpi_check(MPI_Barrier(MPI_COMM_WORLD), "MPI_Barrier");

        /* --- Gather and record (untimed) ---------------------------------- */
        uint64_t c[C_COUNT] = {count, plain_bytes, written};
        eb_mpi_check(MPI_Gather(t, T_COUNT, MPI_DOUBLE, all_t, T_COUNT, MPI_DOUBLE, 0, MPI_COMM_WORLD), "MPI_Gather");
        eb_mpi_check(MPI_Gather(c, C_COUNT, MPI_UINT64_T, all_c, C_COUNT, MPI_UINT64_T, 0, MPI_COMM_WORLD),
                     "MPI_Gather");
        if (rank == 0) {
            const int warm = trial < cfg.warmup;
            double max_t[T_COUNT] = {0};
            for (uint64_t r = 0; r < nranks; r++) {
                const double *rt = all_t + r * T_COUNT;
                const uint64_t *rc = all_c + r * C_COUNT;
                rf_printf(rf, cfg.results, "%" PRIu64 "\t%d\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64 "\t%" PRIu64, trial, warm, r,
                        rc[C_CHUNKS], rc[C_PLAIN], rc[C_WRITTEN]);
                for (int i = 0; i < T_COUNT; i++) {
                    rf_printf(rf, cfg.results, "\t%.9f", rt[i]);
                    if (rt[i] > max_t[i]) max_t[i] = rt[i];
                    if (!warm) stats_add(&st_phase[i], rt[i]);
                }
                rf_printf(rf, cfg.results, "\n");
            }
            rf_flush(rf, cfg.results);
            if (!warm) {
                const double mib = (double)cfg.total_bytes / (1024.0 * 1024.0);
                if (max_t[T_TOTAL] > 0) stats_add(&st_tput_total, mib / max_t[T_TOTAL]);
                if (max_t[T_ENC] > 0) stats_add(&st_tput_enc, mib / max_t[T_ENC]);
                if (max_t[T_IO] > 0) stats_add(&st_tput_io, mib / max_t[T_IO]);
            }
        }
    }

    /* --- Final file-size check (untimed, after the last trial) ----------- */
    if (cfg.mode == MODE_IO) {
        MPI_File fh = MPI_FILE_NULL;
        char what[4200];
        snprintf(what, sizeof what, "MPI_File_open(%s, read-only size check)", path);
        eb_mpi_check(MPI_File_open(io_comm, path, MPI_MODE_RDONLY, MPI_INFO_NULL, &fh), what);
        MPI_Offset size = 0;
        eb_mpi_check(MPI_File_get_size(fh, &size), "MPI_File_get_size");
        eb_mpi_check(MPI_File_close(&fh), "MPI_File_close");
        if (size < 0 || (uint64_t)size != expect_size)
            eb_die("%s is %lld bytes after the last trial; expected %" PRIu64, path, (long long)size, expect_size);
    }

    /* --- Summary ------------------------------------------------------------ */
    if (rank == 0) {
        rf_flush(rf, cfg.results);
        errno = 0;
        if (fclose(rf))
            eb_die("closing results file %s failed: %s", cfg.results, strerror(errno ? errno : EIO));
        uint64_t total_written = 0;
        for (uint64_t r = 0; r < nranks; r++)
            total_written += all_c[r * C_COUNT + C_WRITTEN];
        printf("enc_bench: mode=%s suite=%s lib=%s layout=%s ranks=%" PRIu64 "\n",
               cfg.mode == MODE_IO ? "io" : "compute", eb_suite_name(cfg.suite),
               encrypted ? eb_lib_name(cfg.lib) : "n/a", cfg.mode == MODE_IO ? eb_layout_name(cfg.layout) : "n/a",
               nranks);
        char batch_str[32] = "all";
        if (cfg.batch_chunks)
            snprintf(batch_str, sizeof batch_str, "%" PRIu64, cfg.batch_chunks);
        printf("  payload=%" PRIu64 " B chunk=%" PRIu64 " B chunks=%" PRIu64 " batch_chunks=%s sync=%s trials=%" PRIu64
               " warmup=%" PRIu64 "\n",
               cfg.total_bytes, cfg.chunk_size, nchunks, batch_str, cfg.sync ? "on" : "off", cfg.trials, cfg.warmup);
        printf("  bytes written per trial (incl. headers and tags): %" PRIu64 "\n", total_written);
        printf("  %-8s %12s %12s %12s   (seconds, over ranks x measured trials)\n", "phase", "min", "mean", "max");
        const int show[] = {T_ENC, T_IO, T_TOTAL, T_OPEN, T_WRITE, T_SYNC, T_CLOSE};
        for (size_t i = 0; i < sizeof show / sizeof show[0]; i++) {
            const stats *s = &st_phase[show[i]];
            printf("  %-8s %12.6f %12.6f %12.6f\n", t_names[show[i]], s->min, s->n ? s->sum / s->n : 0.0, s->max);
        }
        printf("  throughput (payload MiB / slowest rank's time; mean [min, max] over trials):\n");
        const struct { const char *name; const stats *s; } tp[] = {
            {"total", &st_tput_total}, {"enc", &st_tput_enc}, {"io", &st_tput_io}};
        for (size_t i = 0; i < 3; i++) {
            if (tp[i].s->n)
                printf("    %-6s %10.1f MiB/s [%.1f, %.1f]\n", tp[i].name, tp[i].s->sum / tp[i].s->n,
                       tp[i].s->min, tp[i].s->max);
            else
                printf("    %-6s n/a (zero time)\n", tp[i].name);
        }
        printf("  results: %s\n", cfg.results);
        if (cfg.mode == MODE_IO)
            printf("  files from trial %" PRIu64 " kept at %s%s\n", ntrials - 1, cfg.output,
                   cfg.layout == EB_LAYOUT_SHARED ? ".shared.dat" : ".rankNNNNNN.dat");
        if (fflush(stdout) || ferror(stdout))
            eb_die("writing the summary to stdout failed");
        free(all_t);
        free(all_c);
    }

    enc_ctx_destroy(ctx);
    free(staging);
    free(plain);
    eb_mpi_check(MPI_Finalize(), "MPI_Finalize");
    return 0;
}
