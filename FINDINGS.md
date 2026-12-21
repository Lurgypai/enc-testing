# Findings

Running log of what this project has done, hiccups to know when
replicating it, and insights. See [AGENTS.md](AGENTS.md) for what belongs
here. Raw results are archived separately and indexed in
[Results index](#results-index).

## Project log

- **2026-12-16:** Project guidance drafted in [AGENTS.md](AGENTS.md),
  based on [`../test/AGENTS.md`](../test/AGENTS.md) and
  [`../alternate-dml-testing/AGENTS.md`](../alternate-dml-testing/AGENTS.md).
  The design decisions so far are MPI-IO with shared-file and
  file-per-rank options, one thread per rank, raw-byte output, readback
  as a separate test mode, and the key read from `EW_KEY`.

- **2026-12-16:** Created `enc_wrapper` branch `assisted/dev` from
  `AddIndex` (`388a5be`), pushed it to `origin`, and pointed the
  `enc_wrapper` submodule at it (`branch = assisted/dev` in
  `.gitmodules`). All `enc_wrapper` development happens on this branch.
  `scripts/setup.sh --profile local --clean --test` passed 8/8 CTests,
  with Libgcrypt and Nettle both enabled.

- **2026-12-16:** Added `bench/` with `enc_bench` (raw benchmark, modes
  `io` and `compute`) and `enc_verify` (the separate readback mode), built
  by `scripts/setup.sh`. Usage, the on-disk format, timing definitions,
  and the nonce scheme are in [bench/README.md](bench/README.md).
  Local acceptance passed: 1, 2, and 4 ranks × plaintext, AES-256-GCM,
  and ChaCha20-Poly1305 × shared and per-rank layouts, with an uneven
  payload (5 MiB + 12345 bytes). Verify passed with both the writer's
  rank count and a different one. Files written by Libgcrypt verified
  with Nettle, and the reverse. Tampered ciphertext and tags, and a wrong
  key, all failed verification. An independent Python decoder (system
  `python3-cryptography`) confirmed the documented format. The
  Supervisor re-ran a 3-writer, 2-verifier matrix, a tamper check, the
  compute mode, and the missing-key check.

- **2026-12-17:** Pushed the first commit (`b9b66df`) to `main` at
  <https://github.com/Lurgypai/enc-testing>. Created and pushed branch
  `assisted/dev` from it for development, matching the `enc_wrapper`
  submodule's branch name. Clone with `--recurse-submodules`.

- **2026-12-17:** `scripts/setup.sh` now warns and builds missing crypto
  libraries locally instead of exiting. Sources go in `.setup/source`
  and installs in `.setup/install`, and it generates `.setup/env.sh`.
  The local versions are libgpg-error 1.56, Libgcrypt 1.11.2, and Nettle
  4.0, each with a pinned SHA-256. `--local-deps` forces the local path.
  Supervisor check: a fresh tree with system `.pc` files hidden
  (`PKG_CONFIG_LIBDIR` set to an empty directory) warned, built all
  three in about 51 s, and passed 8/8 CTests. Without `env.sh` sourced,
  `ldd` resolved the local libraries through RUNPATH. A Nettle
  ChaCha20-Poly1305 write with 2 ranks verified with 3 ranks, sourcing
  `env.sh` twice under `set -u` produced no duplicate `PATH` entries,
  and the tarball hashes matched the pinned values.

- **2026-12-17:** Added `scripts/perlmutter/`.
  - `env.sh` loads `cpu PrgEnv-gnu cray-mpich` (and `cmake` only if
    older than 3.20), exports `CRAYPE_LINK_TYPE=dynamic`, and is sourced
    by `setup.sh --profile perlmutter`. `SETUP_SKIP_MODULES=1` skips the
    module loads.
  - `job.sh [plan] smoke|compute|io` is the stage runner for sbatch or
    salloc. Each writer gets a fresh `EW_KEY`, kept only in the launch
    environment. Each case gets its own directory, the TSV row counts
    are checked, and a `cases.tsv` summary marks PASS or FAIL. The smoke
    stage adds the Nettle cases and an MPI_Abort forwarding check.
    `compute` takes `ENC_LAUNCH_OPTS` for placement variants and records
    the binding with `probe-binding.sh`.
  - `README.md` has the commands.
  - Supervisor check: local smoke at small sizes passed 18/18, including
    the expected failures. The abort message reached the log, and a grep
    of the run dir for the key found nothing. None of this has been
    tested on Perlmutter yet, including the Lmod init in batch jobs, the
    sbatch path, srun binding output, and abort forwarding under srun.

- **2026-12-21:** Added `scripts/perlmutter/collect.sh <jobid>`. It
  combines the job's `.out`, `sacct` (compared against `cases.tsv`), each
  `cases.tsv`, log tails for failed cases, the environment and build
  info, and compute binding and throughput into
  `reports/report-<jobid>.txt`, plus a tarball without data files. Any
  run of 64 or more hex characters is redacted, which keeps 40-hex git
  revisions. `job.sh` now prints `== job.sh exit status: N ==`.
  Supervisor check: a local smoke run with an injected bad suite was
  reported as FAIL with the failing cases' log tails. A key planted in a
  log was absent from both the report and the tarball, and the tarball
  had no `.dat` files. Untested against real Slurm: the `sacct` field
  output, the state of the MPI_Abort step (`FAILED` or `CANCELLED`), and
  the grouping of srun binding output.

## Environment and setup

- **Local workstation (2026-12-16):** Debian, GCC 14.2.0, MPICH (Hydra
  launcher), CMake, and pkg-config are on `PATH`. System development
  packages include Libgcrypt 1.11.0, libgpg-error 1.51, and Nettle
  3.10.1, so the source-build fallback in
  `../alternate-dml-testing/scripts/setup-enc-wrapper.sh` should not be
  needed locally. Confirmed by local builds on 2026-12-16. MPICH runs
  locally without the `UCX_TLS` workaround.
- **Starting `enc_wrapper` revision:** both sibling projects use
  `388a5bed1e3bd499231ef2a150c6a5d32b5ff738` ("Add authenticated
  encryption contexts and Nettle support"). The PDC checkout at
  `../test/pdc-encryption/source/enc_wrapper` has an untracked
  `wrapper/out/` directory and no other local changes.

- **`enc_wrapper` default branch is stale (2026-12-16):** upstream
  `main` (`171f38f`, Apr 2026) is 17 commits behind `AddIndex`
  (`388a5be`), with nothing of its own. `main` lacks the context API
  (`enc_context.h`), AEAD suites, the shared-library build, and all
  CTests. The sibling projects build from `AddIndex`. A plain
  `git clone` or `submodule add` lands on `main`, so check out
  `AddIndex` explicitly. Verified with
  `git -C enc_wrapper rev-list --left-right --count origin/main...origin/AddIndex`
  (`0 17`).
- **`scripts/setup.sh` (2026-12-16):** builds and installs
  `enc_wrapper` into `.setup/<profile>/` and records the revision and
  library versions in `build-info.txt`. Against `388a5be` with Nettle ON,
  `--test` passed 8/8 wrapper CTests locally. It passes the library
  paths pkg-config found directly to CMake, because the wrapper's Find
  modules treat `*_ROOT_DIR` only as hints and could mix a custom install
  with system files. Use `--clean` when switching revisions, because old
  files stay in the install prefix.

## Perlmutter

- **False "registers no CTests" on Perlmutter (2026-12-21, user report):**
  `setup.sh --profile perlmutter --test` stopped with that error at
  `388a5be`, which has 8 tests. The cause was `ctest -N | grep -q` under
  `set -o pipefail`. `grep -q` exits on its first match, so if ctest is
  still writing, it gets SIGPIPE (exit 141) and the pipeline counts as
  failed. Whether this happens depends on timing: it never did locally,
  and it did on Perlmutter. The build and install had succeeded; only the
  test step was skipped. The fix captures the output first, and reports
  a failing `ctest -N` as a separate error. The audit found the same race
  in 8 places in `collect.sh`, where it could kill the script silently
  with exit 141, plus two loops whose last iteration returned non-zero
  under `set -e`. All were fixed. Supervisor check: setup with a fake
  `ctest` that sleeps between lines now passes 8/8. **Lesson:** in these
  scripts, never put an early-exiting reader (`grep -q`, `head`, or an
  awk/sed `exit`) at the end of a pipeline in a condition or assignment.

- The `module load` lines in `scripts/setup.sh`'s Perlmutter profile
  come from the sibling's `scripts/profiles/perlmutter.sh` and have not
  been checked yet.
- `enc_bench` has not been built with the Cray `cc` wrapper yet, and
  whether FindMPI works with it is unverified.
- **2026-12-17 review:** The module commands and dynamic-link setting
  in [the Perlmutter profile](scripts/setup.sh#L45) are comments. The
  profile relies on the caller's environment, and the checkout has no
  Slurm smoke entry point. When using custom shared crypto libraries,
  check loader resolution on the compute nodes. The local
  `readelf -d` check showed that the benchmark has a RUNPATH for
  `libenc_wrapper.so`, while the wrapper has no RUNPATH for its own
  Libgcrypt and Nettle dependencies. `PKG_CONFIG_PATH` selects build
  dependencies. A custom shared install may also need its library
  directories in the job's runtime environment.
- For the first smoke stage, use a fresh writable scratch directory
  and a distinct output prefix per case. Build with the Cray MPI
  environment and run the wrapper CTests. On one CPU node, cover serial
  and multi-rank runs, both layouts, plaintext and enabled cipher
  backends, compute-only mode, and separate readback. Generate a fresh
  `EW_KEY` for each writer invocation and keep it in the job environment
  through its matching readback. Confirm the timing TSV has a row for
  every rank and trial, check file sizes and readback, and reconcile the
  job and step exit codes with `sacct` before trying two nodes.

- **First Perlmutter build and 1-node smoke test (2026-12-17, user run,
  Slurm job 63381314 on nid200003):**
  - The build used bench `16bd306` and enc_wrapper `388a5be`, both
    clean, with `--profile perlmutter`. The user loaded
    `cpu PrgEnv-gnu cray-mpich` and set `CRAYPE_LINK_TYPE=dynamic` by
    hand, because the profile still has those lines commented out. The
    compiler was Cray `cc` (craype 2.7.36), and the default CMake 3.28.3
    was new enough without a `cmake` module.
  - **Perlmutter has no usable system Libgcrypt.** Setup built Libgcrypt
    1.11.2 and libgpg-error 1.56 locally in `.setup/install`. System
    Nettle 3.9.1 (`/usr/lib64/libnettle.so.8`) was used. `ldd` on a
    compute node resolved the local libraries through RUNPATH.
  - Write and readback passed 12/12: 1 writer with 2 verifiers and 8
    writers with 3 verifiers, × plaintext, AES-256-GCM, and
    ChaCha20-Poly1305 × shared and per-rank, with a 67,121,234-byte
    payload, `--trials 2 --warmup 1`, Libgcrypt, and a fresh key per
    case. Each TSV had the expected row count.
  - Compute mode completed for 1, 8, 32, 64, and 128 ranks with both
    AEAD suites.
  - A missing key printed the error on every rank under `srun`, with
    exit 2. A flipped byte gave `auth_failures=1` and exit 1. Rerunning
    over an existing prefix (3 MiB, then 1 MiB) read back as PASS, so
    the delete plus `MPI_MODE_EXCL` open works on Lustre (`$PSCRATCH`).
  - `sacct` showed all 44 steps `COMPLETED 0:0` except the two
    intentional failures (`.34` exit 2 and `.38` exit 1).
  - **Not yet run:** the Nettle write and readback cases. The MPI_Abort
    path under `srun` is also untested, because both failure checks
    exited normally.

- **Batch smoke stage passed on Perlmutter (2026-12-21, user run, job
  63631084, nid005961, `qos=debug`, 32 s):** 18/18 PASS, and the job and
  batch step were `COMPLETED 0:0`. The build was bench and repo `eb804ff`
  with enc_wrapper `388a5be`. Libgcrypt 1.11.2 and libgpg-error 1.56 were
  local and Nettle 3.9.1 came from the system, with Cray MPICH 9.1.0
  (cpe 26.03, PrgEnv-gnu 8.7.0, gcc-native 14) and Slurm 25.11.9.
  Report: `$PSCRATCH/enc-testing/reports/report-63631084.txt`. This
  verified several things that were previously untested:
  - `scripts/perlmutter/env.sh` loads modules inside a batch job. Lmod
    prints a harmless `"gpu/1.0" replaced with "cpu/1.0"` notice.
  - `job.sh` finds the repo under sbatch. srun `-J` step names show in
    `sacct` and match the case names.
  - Nettle write and readback, plus cross-backend readback with
    Libgcrypt, passed for AES shared and ChaCha per-rank.
  - **MPI_Abort under srun:** the error message was forwarded to the
    log. The step ends as **`CANCELLED`, exit `0:15`**, and the launcher
    returns 143 (SIGTERM), not `FAILED`. `collect.sh` flagged this step
    as unusual. That is a false alarm: an abort step should be expected
    to end `CANCELLED`. Fixed in the commit after `bb532f4`: `collect.sh` now
    treats a `CANCELLED` step as expected in the abort check only. It
    still flags `CANCELLED` in other cases, and OOM or TIMEOUT
    everywhere. Verified by replaying the job's sacct rows.
  - **Fixed (commit after `042734a`):** `collect.sh` used to exit 1
    silently, with no report and nothing on stderr, when its
    reconciliation awk errored. A Worker found this while making the
    abort-check fix. Root cause: the EXIT trap ran while the report
    group's `2> report.err` redirection was still active. The trap wrote
    its own error messages into that file and then deleted it with the
    temp dir. Separately, failures inside `$(...)` arguments and
    `<(...)` were ignored, which could leave a report showing PASS with
    empty fields. Now an `ERR` trap (`set -E`, `inherit_errexit`, which
    needs bash 4.4 or later) records the failing line and call chain.
    The real stderr is restored before the exit handler prints anything,
    a partial report marked INCOMPLETE is written, and the script exits
    non-zero. Process substitutions were replaced with temp files.
    Supervisor check: an injected awk error gave rc=1, the line and awk
    message on stderr, and an INCOMPLETE report. A normal collect still
    gave PASS, 0 flagged steps, and empty stderr.
  - Step `MaxRSS` reads 0 for these short steps, so it is not useful for
    memory checks at this scale.
  - The collector and setup ran at `eb804ff`, before the pipefail fix
    in `3d09fb4`. `collect.sh` happened not to hit the race.

## `enc_wrapper` changes

Record each change, especially breaking ones: what changed, why, the
introducing revision, and how callers migrate.

_No entries yet._

## Benchmark design changes

Departures from the baseline in [AGENTS.md](AGENTS.md#benchmark-design-baseline).

- **Initial `enc_bench` choices (2026-12-16, open for review):**
  - Writes use independent `MPI_File_write_at`, not collective writes,
    because uneven chunk counts give ranks different numbers of batches.
  - Size suffixes K/M/G are decimal and Ki/Mi/Gi are binary, so `5M` is
    not 5 MiB.
  - Encryption is out-of-place, since the wrapper requires buffers that
    do not overlap. The whole plaintext share is generated before timing,
    so peak memory per rank is the payload plus
    `batch × (chunk + tag)`.
  - Each trial deletes and recreates its files outside the timed region.
    Only the last trial's files are kept for verification.
  - The nonce is `BE32(trial) || BE64(global chunk)` and is derived, not
    stored. Rerunning with the same key reuses nonces, so use a fresh
    `EW_KEY` per run.

## Compatibility and software issues

- **Local crypto library builds (2026-12-17):**
  - Libgcrypt and libgpg-error are built as a pair. If either is
    missing or too old, both are built, so a system Libgcrypt is never
    mixed with a local libgpg-error.
  - All local libraries share one prefix. If any library comes from
    `.setup/install`, any others already installed there are also used
    from it.
  - A run that uses no local library deletes a stale `env.sh`, because
    its `LD_LIBRARY_PATH` would override RUNPATH.
  - Nettle 4.0 (`libnettle.so.9`) changes the AEAD digest signature from
    3.x. `enc_nettle.c` already handles this with a
    `NETTLE_VERSION_MAJOR >= 4` check. The local workstation's system
    Nettle is 3.10.1, so local and system Nettle builds differ by a
    major version.
  - Nettle is built with `--disable-public-key`, so it needs no GMP.
  - Building the libraries needs `m4` and `bzip2`, plus outbound HTTPS
    to gnupg.org and ftp.gnu.org. On Perlmutter, run setup on a login
    node, which has network access.
  - The tarball signatures were checked with `gpgv` against keyrings
    from the project sites. The key fingerprints were not checked
    through a separate channel.
  - Since this change, the wrapper's RUNPATH includes the local
    library directory (`CMAKE_INSTALL_RPATH_USE_LINK_PATH`). This
    addresses the earlier review note for local builds. Untested on
    Perlmutter, where a CCE compiler may need `SETUP_DEPS_CC=gcc`.

- **2026-12-17 local review:** A fresh build with
  `SETUP_ROOT="$PWD/.setup/review" scripts/setup.sh --profile local --test --jobs 4`
  passed 8/8 wrapper CTests at benchmark revision `b9b66df` and wrapper
  revision `388a5be`. In this session MPI initialization failed with a
  UCX shared-memory error. The documented
  `UCX_TLS=self,sysv MPIR_CVAR_NOLOCAL=1` workaround enabled all 18 local
  write/readback cases. The matrix used 1, 3, and 4 writer ranks, 2
  verifier ranks, both layouts, plaintext and both AEAD suites, 2,051
  payload bytes, 1,025-byte chunks, one warmup, two measured trials,
  and `--sync`. It exercised a one-byte final chunk, an idle rank,
  cross-backend readback, and TSV row and payload counts. AES compute
  mode and wrong-key rejection also passed.
- [Results output](bench/src/enc_bench.c#L275) can report success with a
  missing or incomplete timing TSV. A one-rank compute case with
  `--results /dev/full` exited zero because the result of `fflush` is
  ignored and `fclose` does not recover that error. Setting `--results`
  to the shared data filename also exited zero and left only the data file.
- [Trial cleanup](bench/src/enc_bench.c#L301) ignores deletion failures
  before opening an existing file for writes. In a scratch directory
  without directory write permission but with a writable data file, a
  1-byte run over a previous 257-byte run exited zero. Readback found
  the old 385-byte file length where the new header implied 129 bytes.
- The [trial count check](bench/src/enc_bench.c#L119) can overflow before
  testing the limit. A plaintext compute run with
  `--trials 18446744073709551615 --warmup 1` exited zero with no timing
  rows. Code review also found unchecked size arithmetic in the
  [writer buffers](bench/src/enc_bench.c#L206) and
  [verifier buffers](bench/src/enc_verify.c#L181), including the
  verifier's user-controlled batch size. Validate the arithmetic before
  allocating buffers or converting file offsets.
- **Fixed (2026-12-17, see the commit after `f4b8109`):** the four review
  issues above now fail clearly with a non-zero exit. The original
  entries are kept above for reference.
  - Every results-file write, flush, and close is checked. A `--results`
    path that resolves to a data file (including through symlinks or
    hard links) is rejected.
  - A failed delete of the previous output aborts the run. The timed
    open now uses `MPI_MODE_EXCL`, and an untimed check after the last
    trial compares each kept file's size with the expected size.
    `open_s` now times an exclusive create. Its cost on Lustre is
    untested.
  - `--trials + --warmup` is limited to 2^32 − 1 because the nonce
    trial field is 32 bits. Other numeric options are validated.
  - Buffer sizes and offsets use checked arithmetic. `enc_verify`
    validates every header field and the file size before allocating
    anything.
  - The Worker also fixed four related problems:
    - Error messages were lost when `MPI_Abort` killed processes before
      Hydra forwarded their stderr. The program now pauses 0.3 s before
      aborting. Whether that is enough under `srun` is untested.
    - The staging buffer was oversized when the chunk size exceeded the
      payload.
    - `enc_verify` passed the wrong output capacity to `enc_ctx_open`.
    - Return values from the results-header helper calls were unchecked.
  - Supervisor check: the reproducers for `/dev/full`, a results path
    that is the data file, a directory without write permission, and the
    trial-count overflow all exit non-zero. A truncated file and a
    corrupted header field make `enc_verify` exit 1. A 4-writer,
    3-verifier matrix passed for all suites and layouts. 8/8 CTests pass.
- **Local MPI is intermittent (2026-12-17):** the review session and the
  Task 4 Worker needed `UCX_TLS=self,sysv MPIR_CVAR_NOLOCAL=1` because of
  UCX shared-memory errors. Supervisor runs in the same period did not.
  Hypothesis: the errors depend on the sandbox or shared-memory state
  of the session that launches the job.

## Insights

- **Rank skew shows up in collective close and sync (2026-12-16):** in
  the shared layout, `MPI_File_close` and `MPI_File_sync` are
  collective. A rank with little data spends its time in `close_s` or
  `sync_s` waiting for slower ranks. In a 4-rank local run, a rank
  holding 12 KB showed about 0.04 s in close. The results split I/O into
  open, write, sync, and close so this stays visible. Compare per-rank
  `write_s` as well as `io_s` when reading shared-file results.

- **Encryption-only throughput plateaus at about 100 GiB/s per node
  (2026-12-17, job 63381314):** in compute mode with 1 GiB per rank,
  `--cpu-bind=cores`, and default placement, both suites scaled almost
  linearly to 8 ranks. AES-256-GCM went from 6.8 to 53 GiB/s and
  ChaCha20-Poly1305 from 3.2 to 26 GiB/s. Both then flattened at about
  92–104 GiB/s for 32, 64, and 128 ranks, and at 128 ranks the two
  suites were equal (about 102.6 GiB/s). Per-rank throughput at 128
  ranks was about 0.8 GiB/s.
  - **Hypothesis:** memory bandwidth is the limit. Sealing reads the
    plaintext and writes ciphertext into a staging buffer that does not
    fit in cache, so it moves at least 2–3 bytes of memory traffic per
    payload byte. That brings the plateau close to the node's DRAM
    bandwidth, and explains why the cipher choice stops mattering.
  - **Untested:** rank placement across sockets and NUMA domains, CPU
    frequency under load, and the effect of `--batch-chunks` (staging
    buffer size). A controlled test should vary these.

- **Backend choice matters a lot (2026-12-21, job 63631084, 8 ranks,
  64 MiB, small sample):** in smoke-sized io runs, Nettle 3.9.1 reached
  about 14.9 GiB/s encryption throughput for AES-256-GCM, compared with
  44 GiB/s for Libgcrypt 1.11.2, which is about 3× slower. For
  ChaCha20-Poly1305 Nettle reached about 2.9 GiB/s against 20.6 GiB/s,
  about 7× slower. That is roughly one Libgcrypt rank's ChaCha speed
  spread over 8 ranks. Hypothesis: the system Nettle 3.9.1 build lacks,
  or doesn't select, optimized x86-64 code for ChaCha20 or Poly1305 on
  Milan. Libgcrypt has AVX2 implementations. This needs a compute-mode
  comparison of the backends before drawing conclusions.
- **Per-rank files wrote much faster than a shared file (same job, 8
  ranks, 64 MiB, `$PSCRATCH`):** plaintext I/O reached about 4.8 GiB/s
  with per-rank files against 0.71 GiB/s with one shared file. AES and
  ChaCha showed the same gap (about 4.5 against 1.0 GiB/s). With 1 rank
  the two layouts were equal (about 0.95 GiB/s). Hypothesis: with the
  default Lustre layout, a small shared file sits on few OSTs and its
  ranks contend for extent locks, while per-rank files spread across
  OSTs. These runs were tiny and unsynced, so check stripe settings
  (`lfs getstripe`) and repeat at the io stage's sizes with `--sync`.
- The node reported `CPU(s) scaling MHz: 69%` in `lscpu` during the
  job. This is a reminder to record clock behavior when interpreting
  the compute plateau.

## Results index

Map each archived result set to its project stage, revisions, and
configuration once the archiving method is agreed.

| Stage | Location | Revisions | Configuration |
| --- | --- | --- | --- |
| Perlmutter 1-node smoke (2026-12-17) | `$PSCRATCH/enc-testing/smoke-63381314` (user's scratch, not archived) | bench `16bd306`, enc_wrapper `388a5be`, Libgcrypt 1.11.2 (local) | Job 63381314. Write and readback on 1 and 8 ranks, plus compute mode at 1–128 ranks with 1 GiB per rank. |
| Perlmutter batch smoke (2026-12-21) | `$PSCRATCH/enc-testing/smoke-63631084`, `reports/report-63631084.{txt,tar.gz}` (user's scratch, not archived) | repo and bench `eb804ff`, enc_wrapper `388a5be`, Libgcrypt 1.11.2 (local), Nettle 3.9.1 (system) | Job 63631084. `job.sh smoke` with 18 cases: 1:2 and 8:3 write/readback, 3 suites, 2 layouts, Nettle and the failure checks. 2 trials and 1 warmup. |
