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

- The `module load` lines in `scripts/setup.sh`'s Perlmutter profile
  come from the sibling's `scripts/profiles/perlmutter.sh` and have not
  been checked yet.
- `enc_bench` has not been built with the Cray `cc` wrapper yet, and
  whether FindMPI works with it is unverified.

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

_No entries yet._

## Insights

- **Rank skew shows up in collective close and sync (2026-12-16):** in
  the shared layout, `MPI_File_close` and `MPI_File_sync` are
  collective. A rank with little data spends its time in `close_s` or
  `sync_s` waiting for slower ranks. In a 4-rank local run, a rank
  holding 12 KB showed about 0.04 s in close. The results split I/O into
  open, write, sync, and close so this stays visible. Compare per-rank
  `write_s` as well as `io_s` when reading shared-file results.

## Results index

Map each archived result set to its project stage, revisions, and
configuration once the archiving method is agreed.

_No entries yet._
