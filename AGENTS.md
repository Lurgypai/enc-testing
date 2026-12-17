# Raw encryption benchmark

Measure raw `enc_wrapper` encryption cost with plain MPI, both serially
and with parallelism, so the PDC, ADIOS2, and Zarr results in
[`../test`](../test/AGENTS.md) and
[`../alternate-dml-testing`](../alternate-dml-testing/AGENTS.md) can be
compared against a baseline with no data-management library. This
project also extends `enc_wrapper` with new functionality and encryption
backends. Keep work focused on the benchmark and those extensions.

## Supervisor and Worker

- The Supervisor owns design, task assignment, review, and acceptance.
  Delegate every code and script change to a Worker. The Supervisor may
  directly edit project guidance and maintain [FINDINGS.md](FINDINGS.md).
- The Worker implements the assigned change, verifies it through the
  relevant build, test, or benchmark entry point, and hands it back with
  the changed files, verification commands and results, and any open
  issues.
- The Supervisor reviews the changes and independently checks acceptance
  before calling the task complete. The Supervisor records verified
  findings in [FINDINGS.md](FINDINGS.md).

## `enc_wrapper`

- `enc_wrapper` (<https://github.com/Lurgypai/enc_wrapper>) is part of
  this project's scope. Expect to add functionality and new encryption
  backends. Track the revision in use rather than pinning one, and record
  the revision used for every build and benchmark run.
- Breaking changes are acceptable when needed. The PDC work in `../test`
  and the ADIOS2 and Zarr plugins in `../alternate-dml-testing` will be
  updated to match. Document each breaking change: what changed, why, the
  revision that introduced it, and how callers migrate. Keep the
  wrapper's own tests passing, and add tests for new backends and API
  behavior.
- The current context API is in `wrapper/include/enc_context.h`. A
  context must be used by one thread at a time, and every seal under a
  key needs a unique nonce across all ranks and contexts. Keep these rules
  in mind when extending the API, and document any change to them.
- Read the key from `EW_KEY`, for example
  `export EW_KEY="$(openssl rand -hex 32)"`. Never log, print, or record
  keys.

## Benchmark design baseline

This is a starting point. Re-evaluate and branch from it as
implementation and early results require, and record design changes in
[FINDINGS.md](FINDINGS.md).

- **Workload.** Each run writes a configurable number of raw bytes split
  across a configurable number of MPI ranks, with one thread per rank.
  Configuration includes total payload, chunk size, rank count, and
  encryption configuration (plaintext, or a suite and backend).
  Plaintext is the control. 1 MiB chunks and the sibling payload sizes
  are good defaults for matching the other projects.
- **I/O.** Use MPI-IO, with an option for a single shared file or one
  file per rank. Files hold raw bytes: ciphertext plus whatever nonces and
  tags are needed for later verification, in a documented layout.
- **Timing.** Time the encryption calls, the I/O, and the total
  separately using `MPI_Wtime`, with barriers at phase boundaries. Report
  times per rank so the slowest rank and spread are visible. Define what
  each endpoint covers, such as key setup and the sync or close calls.
- **Parallelism.** Measure how encryption and I/O time scale with rank
  count. A compute-only mode without I/O helps isolate raw cipher cost.
- **Readback verification.** Implement readback as a separate test mode
  that runs independently of the raw benchmark. It reads the files,
  decrypts them, checks the tags, and compares the plaintext with the
  expected data.

## Setup and runs

- Agree on the setup and script layout before implementing it. Provide
  entry points for local MPI and Perlmutter Slurm. Use compatible
  installed dependencies where available and install missing
  dependencies locally.
- Use the [local MPI guide](../test/pdc_helper_scripts/local-debug/README.md),
  the [Perlmutter benchmark guide](../test/pdc_helper_scripts/ew-enc-benchmarks/README.md),
  and [`../alternate-dml-testing/scripts/setup-enc-wrapper.sh`](../alternate-dml-testing/scripts/setup-enc-wrapper.sh)
  as references for environment, process layout, job staging, and the
  `enc_wrapper` build. If the local MPI environment has shared-memory
  restrictions, export `UCX_TLS=self,sysv MPIR_CVAR_NOLOCAL=1`.
- On Perlmutter, check byte and file quotas before large runs. Increase
  the scale one stage at a time and validate each stage before
  submitting the next. Verify jobs by ID and reconcile with Slurm
  accounting before reporting results.

## Findings

Keep [FINDINGS.md](FINDINGS.md) beside this file. The Supervisor owns
it. Its purpose is to track what the project has done, the hiccups
someone replicating the work would need to know, and the insights found
along the way. It does not hold raw benchmark results.

- Record key findings and insights, labeling untested explanations as
  hypotheses.
- Record hiccups, workarounds, and changes needed for local or
  Perlmutter testing, along with compatibility or software issues such as
  library versions, compilers, MPI implementations, and filesystem
  behavior.
- Record `enc_wrapper` changes, including breaking changes and the
  revisions that introduced them.
- Cite source paths, commits, commands, or Slurm job IDs so findings can
  be verified. When a later change supersedes a finding, keep the
  original and note what replaced it.
- Results will be archived separately once a standard method is agreed.
  Keep a section in FINDINGS.md that maps each set of archived results to
  the project stage, revisions, and configuration that produced it.

## Missing dependencies

`scripts/setup.sh` warns and builds a workspace-local copy of a missing
library the benchmark needs (currently Libgcrypt, libgpg-error, and
Nettle). Sources go in `.setup/source` and installs in `.setup/install`.
The script generates a sourceable environment script that points to
them. Pin the version and checksum of each local copy in the script.
Adding a new library to that list follows the rule below.

Otherwise, if a script or code change requires a library that is unavailable in
the intended environment, report the library name, the required version
or supported version range, and what needs it. If the project leaves the
version unpinned, say so and identify the version you propose using.

Ask whether to download a workspace-local copy or have the user install
the library. Wait for their choice before installing it. Continue any
work that can proceed without the dependency.
