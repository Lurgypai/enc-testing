# Perlmutter runs

- `env.sh`: the build and run environment. Source it.
- `job.sh`: the stage runner. Use it with sbatch, inside salloc, or locally.
- `probe-binding.sh`: prints each rank's CPUs and NUMA nodes. `job.sh` runs it.
- `collect.sh`: gathers a job's outputs into one report and tarball. See
  [What to send back](#what-to-send-back).

Stages: `smoke` (write/readback matrix, Nettle, expected-failure and
MPI_Abort checks), `compute` (encryption-only scaling), and `io` (write
timing with `--sync`, then readback outside the timing). See the header
of `job.sh` for every setting.

## Setup (login node, which has network access)

```sh
cd /pscratch/sd/k/keeganih/code/enc-testing   # your checkout
git pull && git submodule update --init
scripts/setup.sh --profile perlmutter --clean --test
```

The profile loads `cpu PrgEnv-gnu cray-mpich` (and `cmake` if the default
is older than 3.20) and exports `CRAYPE_LINK_TYPE=dynamic
MPICH_GPU_SUPPORT_ENABLED=0`. If you have already set up the environment
yourself, set `SETUP_SKIP_MODULES=1`.

Before you submit, check the quota and print the plan. The plan shows
every case, the exact commands, and the estimated bytes written. It runs
nothing and creates nothing.

```sh
showquota                                  # scratch bytes and inodes
scripts/perlmutter/job.sh plan smoke       # or compute, io
```

## Submit

Submit from the checkout root. Replace `ACCOUNT` with your project. The
defaults are `-C cpu -q debug -N 1 -t 30`, plus `--licenses=scratch`.

```sh
mkdir -p "$PSCRATCH/enc-testing"
sbatch -A ACCOUNT -o "$PSCRATCH/enc-testing/%x-%j.out" scripts/perlmutter/job.sh smoke
sbatch -A ACCOUNT -o "$PSCRATCH/enc-testing/%x-%j.out" scripts/perlmutter/job.sh compute
sbatch -A ACCOUNT -o "$PSCRATCH/enc-testing/%x-%j.out" scripts/perlmutter/job.sh io
```

Run one stage at a time and check it before you submit the next. The
same commands work inside an allocation:

```sh
salloc -A ACCOUNT -C cpu -q interactive -N 1 -t 30
scripts/perlmutter/job.sh smoke            # then compute, io
```

Each run writes to `$PSCRATCH/enc-testing/<stage>-<jobid>[-TAG]/`. A
repeat run in the same allocation gets a `.2`, `.3`, ... suffix. The
exit status is non-zero if any case fails. The last line of the output and of
`job.log` is `== job.sh exit status: N ==`.

## Overrides (environment variables, also passed through by sbatch)

```sh
# compute: ranks, payload per rank, batch sizes (one case per value), placement
ENC_COMPUTE_RANKS="32 64 128" ENC_COMPUTE_BATCH_CHUNKS="all 64 8" \
ENC_LAUNCH_OPTS="--distribution=block:cyclic" ENC_RUN_TAG=cyclic \
  sbatch -A ACCOUNT -o "$PSCRATCH/enc-testing/%x-%j.out" scripts/perlmutter/job.sh compute
ENC_CPU_BIND=threads ENC_LAUNCH_OPTS="-c 2" ...   # srun --cpu-bind=verbose,threads -c 2

# io: nodes from the allocation (-N), ranks per node, payload per rank
ENC_IO_RANKS_PER_NODE=16 ENC_IO_BYTES_PER_RANK=1Gi sbatch -A ACCOUNT -N 2 ... job.sh io

# smoke: writer:verifier pairs and payload
ENC_SMOKE_PAIRS="1:2 8:3 32:5" ENC_SMOKE_BYTES=256Mi ...

# any stage
ENC_TRIALS=5 ENC_WARMUP=1 ENC_CHUNK=1Mi ENC_LIB=nettle ENC_CLEANUP=1
```

`ENC_CLEANUP=1` deletes each case's `.dat` files after the case is
checked. Without it, the data files are kept.

## Local test

```sh
ENC_PROFILE=local ENC_RUN_ROOT=/tmp/enc-runs \
ENC_CHUNK=1Ki ENC_SMOKE_BYTES=50001 scripts/perlmutter/job.sh smoke
```

Outside Slurm, the launcher is `mpiexec`. Set `ENC_LAUNCHER` to choose
another one. If MPI fails with UCX shared-memory errors, also export
`UCX_TLS=self,sysv MPIR_CVAR_NOLOCAL=1`.

## What to send back

After each job, collect its outputs (on a login node, from the checkout):

```sh
scripts/perlmutter/collect.sh JOBID        # several job ids are fine
```

Send `report-JOBID.txt`. Send `report-JOBID.tar.gz` too if asked. Both
go to `$PSCRATCH/enc-testing/reports/` (set it with `--out DIR`), and the
command prints their paths.

- The report has the job state, PASS/FAIL counts and `job.sh` exit status
  for each run dir, `sacct` with each step matched to its case (failed
  steps of the expected-failure checks are marked `expected`, anything
  else is `FLAG`; the `check-abort` step of `check-abort-forwarded` is
  expected to end `CANCELLED` 0:15 with launcher status 143, because
  Slurm cancels a step that calls MPI_Abort with SIGTERM), the `.out`
  summary (the whole `.out` if it is small), every `cases.tsv`, log
  tails of FAIL and unfinished cases, the environment (modules, nodes,
  `srun --version`, build-info), and for
  compute and io runs a throughput table and each distinct `binding.txt`.
  It warns if the job is still pending or running; collect again when it
  ends.
- The tarball holds the report, the `.out` file, and the run dirs without
  `*.dat` files. Binary files are left out and text files over 4 MiB
  (`ENC_COLLECT_MAX_FILE`) are cut to head and tail; `MANIFEST.txt` lists
  both.
- `collect.sh` finds every run dir of the job under `ENC_RUN_ROOT` (default
  `$PSCRATCH/enc-testing`), including `.2` repeats, `ENC_RUN_TAG` runs, and
  several stages run in one `salloc`. It finds the `.out` from the `-o`
  pattern above, or `enc-bench-JOBID.out` in the submit directory. If
  either is somewhere else, give `--run-dir DIR` (repeatable) or
  `--out-file FILE`. For a local run, pass the timestamp from the run dir
  name (`collect.sh 20261221T153303`) or `--run-dir`.
- Without `sacct`/`squeue` (off Perlmutter) the report says so and goes on.
  `ENC_SACCT` and `ENC_SQUEUE` override the commands.

Keys are never written. As a second guard, every run of 64 or more hex
characters is replaced with `<REDACTED-HEX>` in the report and in every
file in the tarball (git revisions are 40 hex characters and are kept).
That also hides any SHA-256 digest that happens to be in the job
environment. The tarball includes `job-env.txt`, the job environment
without `EW_KEY`; look through it before you share the tarball.

`collect.sh --help` lists every option.
