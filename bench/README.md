# Raw encryption benchmark (`enc_bench`, `enc_verify`)

`enc_bench` encrypts a deterministic payload with `enc_wrapper`'s context
API (`enc_context.h`) and optionally writes it with MPI-IO, one thread per
rank. `enc_verify` is a separate program that reads the files back,
checks every tag, and compares the plaintext. See
[`../AGENTS.md`](../AGENTS.md) for the design baseline.

## Build

```sh
scripts/setup.sh --profile local          # builds enc_wrapper, then bench/
```

The bench is configured into `.setup/<profile>/build/bench` with
`find_package(enc_wrapper CONFIG)` against the enc_wrapper install
(`-DCMAKE_PREFIX_PATH=.setup/<profile>/install`) and `find_package(MPI)`.
Binaries are installed to `.setup/<profile>/install/bin` with an rpath to
`../lib`, so no `LD_LIBRARY_PATH` is needed. Release, `-Wall -Wextra`.
`setup.sh` bakes the bench and enc_wrapper revisions (with worktree state)
into the binaries; they appear in every results file. While the repo has
no commits, the bench revision is recorded as `none (no-commits)`.

### Crypto libraries and `.setup/env.sh`

`setup.sh` takes libgcrypt (>= 1.8), libgpg-error (>= 1.49 with
libgcrypt 1.11.x), and Nettle from pkg-config. If one is missing or too
old, it prints a warning and builds a pinned, SHA-256-verified release
(libgpg-error 1.56, libgcrypt 1.11.2, Nettle 4.0 without GMP) into one
local prefix shared by all profiles:

| Path | Contents |
| --- | --- |
| `.setup/source/` | tarballs, extracted sources, dependency build dirs and logs |
| `.setup/install/` | `bin`, `include`, `lib`, `lib/pkgconfig`, completion markers |
| `.setup/env.sh` | written only when a local dependency is used |

- libgcrypt and libgpg-error are built as a pair when either is unusable.
  Nettle is built only if `ENC_WRAPPER_ENABLE_NETTLE` is not `OFF`.
- A finished local build is reused. Its marker
  (`.setup/install/share/enc-testing-deps/<pkg>.complete`) records the
  version and hash, so a version bump rebuilds it.
- `enc_wrapper` and the bench binaries get a RUNPATH to
  `.setup/install/lib`, so they run without sourcing anything.
  `build-info.txt` marks each library `[system]` or `[local]`.
- `source .setup/env.sh` puts the prefix first on `PATH`,
  `LD_LIBRARY_PATH`, `PKG_CONFIG_PATH`, and `CMAKE_PREFIX_PATH`, for other
  tools that build against the local libraries. Sourcing it twice is
  harmless. A setup run that needs no local library deletes `env.sh`,
  because its `LD_LIBRARY_PATH` would override the system libraries the
  build links against.

```sh
scripts/setup.sh --local-deps     # force local builds (or SETUP_LOCAL_DEPS=1)
scripts/setup.sh --clean-deps     # delete .setup/{install,source,env.sh} first
```

`--clean` removes only `.setup/<profile>/build` and
`.setup/<profile>/install`. See `scripts/setup.sh --help` for all options.

## `enc_bench`

```sh
export EW_KEY="$(openssl rand -hex 32)"    # fresh key per run, see Nonces
mpiexec -n 4 .setup/local/install/bin/enc_bench \
    --mode io --suite aes-256-gcm --lib gcrypt --layout shared \
    --total-bytes 512Mi --chunk-size 1Mi --trials 5 --warmup 1 \
    --output .setup/local/runs/example/run
```

| Option | Default | Meaning |
| --- | --- | --- |
| `--mode io\|compute` | `io` | `io`: encrypt and write with MPI-IO. `compute`: encrypt only; no files, I/O times are 0. |
| `--suite none\|aes-256-gcm\|chacha20-poly1305` | `aes-256-gcm` | `none` is the plaintext control: no cipher calls, the plaintext buffer is written directly, `enc_s` is 0. |
| `--lib gcrypt\|nettle` | `gcrypt` | enc_wrapper backend. Ignored for `none`. |
| `--total-bytes SIZE` | required | Global plaintext payload. `K M G T` are powers of 1000, `Ki Mi Gi Ti` powers of 1024; a trailing `B` is allowed (`5MiB`). |
| `--chunk-size SIZE` | `1Mi` | Plaintext bytes per sealed chunk. |
| `--layout shared\|per-rank` | `shared` | One file opened on `MPI_COMM_WORLD`, or one file per rank opened on `MPI_COMM_SELF`. |
| `--output PREFIX` | `./enc_bench_out` | Files are `PREFIX.shared.dat` or `PREFIX.rankNNNNNN.dat` (6-digit writer rank). The directory must exist. |
| `--results PATH` | `PREFIX.results.tsv` | Results file (written by rank 0). In `io` mode it must not be one of the run's data files (checked by name, by resolved path including symlinks, and by inode if both exist). |
| `--batch-chunks N` | all of the rank's chunks | Chunks per encrypt-then-write batch. |
| `--sync` | off | Call `MPI_File_sync` before close and count it in I/O time. Recorded as `sync=on/off`. |
| `--trials N` | 1 | Measured trials. |
| `--warmup N` | 0 | Warmup trials run first, recorded with `warmup=1`, excluded from the summary. `warmup + trials` must be at most 4294967295, the 32-bit nonce trial field. |

Exit status: 0 on success; 2 for a usage error (including an out-of-range
`--trials`/`--warmup`, a payload whose shared file size with tags and
header would not fit in a signed 64-bit `MPI_Offset`, or a `--results`
path that is a data file), unavailable suite/library, or a
missing/malformed `EW_KEY` (a clear message on rank 0, no MPI abort). Any
MPI or enc_wrapper failure, a failed write/flush/close of the results
file (for example a full disk), a failure to delete a previous output
file other than "no such file", and a wrong file size after the last
trial print the failing call and call `MPI_Abort`. Before aborting, the
failing rank waits 0.3 s so the launcher can forward its message.

### Work distribution

`nchunks = ceil(total / chunk)`. Only the global last chunk can be short.
Whole chunks are split contiguously: rank `r` of `P` gets
`floor(nchunks / P)` chunks, plus one if `r < nchunks % P`, starting
after the chunks of ranks `0..r-1`. Ranks can have zero chunks (more ranks
than chunks); they still take part in the collective open/close, and in
the per-rank layout they write a header-only file.

### Plaintext

The byte at global payload offset `o` is byte `o mod 8` (little-endian) of
`splitmix64(floor(o / 8))`, where `splitmix64` is the standard finalizer
with the `0x9E3779B97F4A7C15` increment (`bench/src/bench_common.c`). It
is generated into the rank's plaintext buffer before the first trial, and
`enc_verify` regenerates it from the chunk's global offset.

### Memory

Per rank: the plaintext buffer (the rank's payload bytes), plus for
encrypted suites one staging buffer of `batch_chunks * (min(chunk_size,
total_bytes) + tag_size)` bytes (`batch_chunks` capped at the rank's
chunk count) that receives ciphertext and tags before each write.
With the default (all chunks in one batch) that is about twice the rank's
payload. `--batch-chunks 1` needs payload + one chunk. Both buffers are
allocated and touched before the first trial. `none` uses no staging
buffer.

### Nonces and key

Every seal uses a 12-byte nonce `trial (u32, big-endian) || global chunk
index (u64, big-endian)`. `trial` counts warmup trials too (0 .. warmup +
trials - 1), so nonces are unique per key across all ranks, chunks, and
trials within one run. No AAD is used. The nonce is not stored: the trial
index is in the file header and the chunk index follows from the record
position.

Rerunning `enc_bench` with the same key reuses the same nonces with
different or identical plaintext. That is harmless for this synthetic
payload but is still nonce reuse; use a fresh `EW_KEY` per run. The key
is read from `EW_KEY` (exactly `2 * key_size` hex characters, 64 for both
suites), never printed or written, and wiped from the stack after context
creation. It is not needed for `--suite none`.

### Timing definitions

All times use `MPI_Wtime`. Per rank, per trial:

Untimed setup, before the first trial: argument parsing, suite query,
key decode, `enc_ctx_create` (one context per rank, reused across
trials), buffer allocation and page touch, plaintext generation, results
file creation.

Untimed per trial: deleting the previous trial's (or a previous run's)
file(s) with `MPI_File_delete`, so each trial creates a fresh file, then
`MPI_Barrier`. A delete that fails for any reason other than a missing
file aborts the run, because a surviving file could keep stale trailing
bytes.

Timed region, started right after the barrier (`t_start`):

1. `open_s`: `MPI_File_open` with `MPI_MODE_CREATE | MPI_MODE_EXCL |
   MPI_MODE_WRONLY` (collective on `MPI_COMM_WORLD` for `shared`,
   `MPI_COMM_SELF` for `per-rank`). `EXCL` makes the open fail rather
   than reuse a file that still exists.
2. Header write (rank 0 for `shared`, every rank for `per-rank`), counted
   in `write_s`.
3. For each batch: `enc_s` accumulates the seal loop (nonce construction
   + `enc_ctx_seal` for every chunk in the batch); `write_s` accumulates
   the `MPI_File_write_at` calls for the batch (independent, not
   collective; split into pieces of at most 1 GiB).
4. `sync_s`: `MPI_File_sync` (collective), only with `--sync`.
5. `close_s`: `MPI_File_close` (collective for `shared`).

`total_s = MPI_Wtime() - t_start` taken right after close (after the last
seal in compute mode), before the closing barrier. `io_s = open_s +
write_s + sync_s + close_s`. In compute mode the I/O columns are 0 and no
file is opened. `total_s - enc_s - io_s` is loop overhead and is
normally negligible.

Collective calls absorb skew: in the `shared` layout a rank that finishes
writing early waits inside `MPI_File_sync`/`MPI_File_close` for the
others, so its `sync_s`/`close_s` include that wait. Use the slowest
rank's `total_s` for throughput and the per-column breakdown to see where
time went.

A closing `MPI_Barrier`, the gathers to rank 0, and writing results rows
are untimed. After the last trial, an untimed check reopens the kept
file(s) read-only and aborts if a size differs from the expected
`128 + sum(len_g + T)`.

### Results file

Rank 0 writes a TSV. Header comment lines (`# key=value`) record the date,
rank-0 host, MPI library version, bench and enc_wrapper revisions, and
the full configuration (mode, suite, lib, ranks, threads per rank, total
bytes, chunk size, chunk count, tag/nonce/header sizes, layout, output
prefix, batch chunks, sync, trials, warmup, nonce scheme, I/O API). Then
one row per rank per trial:

```
trial warmup rank chunks plain_bytes bytes_written enc_s open_s write_s sync_s close_s io_s total_s
```

`bytes_written` includes this rank's tags and, if it wrote one, the
128-byte header (0 in compute mode).

The stdout summary gives min/mean/max of each time column over all ranks
and measured trials, and throughput as `total_bytes` (payload, MiB) over
the slowest rank's `total_s`, `enc_s`, and `io_s` per trial (mean, min,
max over trials). Only the files from the last trial remain on disk.

## On-disk format (format version 1)

Each file is a 128-byte header followed by chunk records. All header
integers are little-endian.

| Offset | Size | Field |
| --- | --- | --- |
| 0 | 8 | magic `ENCBNCH1` |
| 8 | 4 | format version (1) |
| 12 | 4 | header size (128) |
| 16 | 4 | suite: 0 none, 1 aes-256-gcm, 2 chacha20-poly1305 |
| 20 | 4 | layout: 0 shared, 1 per-rank |
| 24 | 4 | tag size `T` (16 for both AEAD suites, 0 for none) |
| 28 | 4 | nonce size (12, or 0 for none) |
| 32 | 4 | trial index used in the nonces |
| 36 | 4 | writer rank count |
| 40 | 4 | writer rank of this file (`0xFFFFFFFF` for shared) |
| 44 | 4 | reserved, 0 |
| 48 | 8 | total payload bytes (global) |
| 56 | 8 | chunk size `C` |
| 64 | 8 | global index of the first chunk in this file (0 for shared) |
| 72 | 8 | number of chunks in this file |
| 80 | 48 | reserved, 0 |

Chunk record `k` of the file (global chunk `g = first + k`) starts at
`128 + k * (C + T)` and is `ciphertext (len_g bytes) || tag (T bytes)`,
where `len_g = min(C, total - g * C)`. For `none` the record is just the
plaintext. The shared file holds all records in global order; each
per-rank file holds that rank's contiguous range. Expected file size:
`128 + sum(len_g + T)` over the file's chunks.

A chunk is decrypted with the file's suite, the key, nonce
`BE32(trial) || BE64(g)`, no AAD, and the detached tag. Any standard
AES-256-GCM or ChaCha20-Poly1305 implementation can read the files (the
layout was cross-checked with Python `cryptography` during development).

## `enc_verify`

```sh
mpiexec -n 3 .setup/local/install/bin/enc_verify --input .setup/local/runs/example/run [--lib nettle]
```

| Option | Default | Meaning |
| --- | --- | --- |
| `--input PREFIX` | required | The `--output` prefix given to `enc_bench`. |
| `--layout auto\|shared\|per-rank` | `auto` | `auto` picks whichever of `PREFIX.shared.dat` / `PREFIX.rank000000.dat` exists (error if both). |
| `--lib gcrypt\|nettle` | `gcrypt` | Backend used to open chunks; independent of the writer's backend. |
| `--batch-chunks N` | 16 | Records read per `MPI_File_read_at`, capped at the largest file's chunk count. Memory: `N * (L + T) + 2 * L` with `L = min(C, total)`, plus one chunk allocated inside `enc_ctx_open`. |
| `--max-report N` | 5 | Failing chunks listed per rank. |

It validates every header field (magic, version, header size, suite,
layout, nonce and tag sizes, zero reserved bytes, writer rank and chunk
range for the layout, a payload-plus-tags size that fits a signed 64-bit
offset, and consistency between per-rank files) and checks the file size
against the header before allocating any buffer from it. Then it opens every
chunk with `enc_ctx_open` and compares against the regenerated plaintext.
It prints files, chunks expected/checked, authentication failures, and
plaintext mismatches. Exit status: 0 only if every chunk was checked,
authenticated, and matched; 1 on any auth failure or mismatch; 2 for
usage or `EW_KEY` errors; header/size/MPI errors abort with a message.

Any verifier rank count works for both layouts. `shared`: the chunks are
redistributed over the verifier ranks with the same block rule. `per-rank`:
verifier rank `v` checks writer files `v, v + P, ...`.

Verification is not timed and is not part of the benchmark.
