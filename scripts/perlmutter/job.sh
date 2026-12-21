#!/usr/bin/env bash
#SBATCH --job-name=enc-bench
#SBATCH --constraint=cpu
#SBATCH --qos=debug
#SBATCH --nodes=1
#SBATCH --time=00:30:00
#SBATCH --licenses=scratch
#SBATCH --output=enc-bench-%j.out
#
# Perlmutter (and local) stage runner for enc_bench / enc_verify.
# See scripts/perlmutter/README.md.
#
# Usage:
#   sbatch -A ACCOUNT [-o FILE] scripts/perlmutter/job.sh STAGE   batch job
#   scripts/perlmutter/job.sh STAGE                               inside salloc, or locally
#   scripts/perlmutter/job.sh plan STAGE                          print cases and commands only
#
# STAGE: smoke | compute | io
#
# Each case gets its own directory and output prefix under
#   ${ENC_RUN_ROOT:-$PSCRATCH/enc-testing}/<stage>-<jobid or timestamp>[-ENC_RUN_TAG]/
# with cases.tsv (case, expectation, exit codes, row check, PASS/FAIL), the
# per-step logs, and the run environment. Exits non-zero if any case fails
# its expectation. A fresh EW_KEY is generated for every writer invocation
# and only lives in the environment of that case's launches; it is never
# printed or written.
#
# Environment (defaults in brackets):
#   General
#     ENC_RUN_ROOT        run root [$PSCRATCH/enc-testing]
#     ENC_RUN_TAG         suffix for the run directory name (e.g. cyclic)
#     ENC_PROFILE         setup profile whose binaries to use [perlmutter]
#     SETUP_ROOT          setup tree [<repo>/.setup]
#     ENC_BIN_DIR         binaries [$SETUP_ROOT/$ENC_PROFILE/install/bin]
#     ENC_REPO            repo checkout (only if it cannot be found)
#     SETUP_SKIP_MODULES  1 = do not load modules (perlmutter profile)
#     ENC_LAUNCHER        srun | mpiexec | mpirun [srun inside Slurm, else mpiexec]
#     ENC_CPU_BIND        srun --cpu-bind type, prefixed with verbose, [cores]
#     ENC_LAUNCH_OPTS     extra launcher options, word-split, used for every
#                         launch (e.g. "--distribution=block:cyclic -c 2")
#     ENC_NODES           nodes for smoke and compute launches [1]
#     ENC_CHUNK           chunk size [1Mi]
#     ENC_LIB             writer backend for the main matrices [gcrypt]
#     ENC_TRIALS/ENC_WARMUP  [smoke 2/1, compute 3/1, io 2/1]
#     ENC_CLEANUP         1 = delete a case's .dat files after it is checked
#   smoke
#     ENC_SMOKE_PAIRS     writer:verifier rank pairs ["1:2 8:3"]
#     ENC_SMOKE_BYTES     payload per write/readback case [67121234]
#     ENC_SMOKE_SUITES    ["none aes-256-gcm chacha20-poly1305"]
#     ENC_SMOKE_LAYOUTS   ["shared per-rank"]
#     ENC_SMOKE_NETTLE_PAIR  pair for the Nettle cases [last of ENC_SMOKE_PAIRS]
#     ENC_SMOKE_CHECK_RANKS  ranks for the failure checks [2]
#   compute
#     ENC_COMPUTE_RANKS   ["1 8 32 64 128"]
#     ENC_COMPUTE_SUITES  ["aes-256-gcm chacha20-poly1305"]
#     ENC_COMPUTE_BYTES_PER_RANK  [1Gi]
#     ENC_COMPUTE_BATCH_CHUNKS    list; "all" = bench default ["all"]
#   io
#     ENC_IO_NODES        [$SLURM_JOB_NUM_NODES, else 1]
#     ENC_IO_RANKS_PER_NODE  [8]
#     ENC_IO_BYTES_PER_RANK  [256Mi]
#     ENC_IO_SUITES       ["none aes-256-gcm chacha20-poly1305"]
#     ENC_IO_LAYOUTS      ["shared per-rank"]
#     ENC_IO_BATCH_CHUNKS [all]
#     ENC_IO_VERIFY_RANKS [writer ranks]
set -euo pipefail

# Never inherit a key: the missing-key check needs it unset, and every
# writer gets its own.
unset EW_KEY

die() { printf 'ERROR: job.sh: %s\n' "$*" >&2; exit 2; }
usage() { awk 'NR > 9 && /^#/ { sub(/^# ?/, ""); print; next } NR > 9 { exit }' "${BASH_SOURCE[0]}"; }

# --- Arguments -----------------------------------------------------------
plan=false
stage=
while (($#)); do
    case $1 in
        plan|--plan|--dry-run) plan=true ;;
        smoke|compute|io) [[ -z $stage ]] || die "more than one stage given"; stage=$1 ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown argument '$1' (expected [plan] smoke|compute|io)" ;;
    esac
    shift
done
[[ -n $stage ]] || { usage >&2; die "no stage given"; }

# --- Repository ----------------------------------------------------------
# Under sbatch the script runs from a spool copy, so fall back to the submit
# directory.
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
if [[ -n ${ENC_REPO:-} ]]; then
    repo=$ENC_REPO
elif [[ -f $script_dir/../../bench/CMakeLists.txt ]]; then
    repo=$(cd -- "$script_dir/../.." && pwd -P)
elif [[ -n ${SLURM_SUBMIT_DIR:-} && -f $SLURM_SUBMIT_DIR/bench/CMakeLists.txt ]]; then
    repo=$SLURM_SUBMIT_DIR
else
    die "cannot find the enc-testing checkout; submit from its root or set ENC_REPO"
fi
[[ -f $repo/scripts/perlmutter/probe-binding.sh ]] || die "$repo is not an enc-testing checkout"

profile=${ENC_PROFILE:-perlmutter}
setup_root=${SETUP_ROOT:-$repo/.setup}
bin_dir=${ENC_BIN_DIR:-$setup_root/$profile/install/bin}
build_info=$setup_root/$profile/build-info.txt
bench=$bin_dir/enc_bench
verify=$bin_dir/enc_verify
probe=$repo/scripts/perlmutter/probe-binding.sh

if ! $plan && [[ $profile == perlmutter ]]; then
    source "$repo/scripts/perlmutter/env.sh" || die "scripts/perlmutter/env.sh failed (SETUP_SKIP_MODULES=1 skips the modules)"
fi
if ! $plan; then
    [[ -x $bench && -x $verify ]] || die "enc_bench/enc_verify not found in $bin_dir; run scripts/setup.sh --profile $profile"
fi

# --- Launcher ------------------------------------------------------------
launcher=${ENC_LAUNCHER:-}
if [[ -z $launcher ]]; then
    if [[ -n ${SLURM_JOB_ID:-} ]] || { $plan && command -v srun >/dev/null; }; then
        launcher=srun
    elif command -v mpiexec >/dev/null; then
        launcher=mpiexec
    elif command -v mpirun >/dev/null; then
        launcher=mpirun
    else
        die "no launcher found (srun, mpiexec, mpirun); set ENC_LAUNCHER"
    fi
fi
case $launcher in srun|mpiexec|mpirun) ;; *) die "ENC_LAUNCHER must be srun, mpiexec, or mpirun" ;; esac
$plan || command -v "$launcher" >/dev/null || die "launcher $launcher not found"
cpu_bind=${ENC_CPU_BIND:-cores}
read -r -a launch_opts <<< "${ENC_LAUNCH_OPTS:-}"

# --- Sizes and settings ----------------------------------------------------
# to_bytes SIZE: K M G T = 1000^n, Ki Mi Gi Ti = 1024^n, optional trailing B.
to_bytes() {
    local s=$1 n unit mult
    [[ $s =~ ^([0-9]+)([KMGT]i?)?B?$ ]] || die "bad size '$s'"
    n=${BASH_REMATCH[1]} unit=${BASH_REMATCH[2]}
    case $unit in
        '') mult=1 ;; K) mult=1000 ;; M) mult=1000000 ;; G) mult=1000000000 ;; T) mult=1000000000000 ;;
        Ki) mult=1024 ;; Mi) mult=$((1024**2)) ;; Gi) mult=$((1024**3)) ;; Ti) mult=$((1024**4)) ;;
    esac
    printf '%d\n' $((10#$n * mult))
}
posint() { [[ $2 =~ ^[1-9][0-9]*$ ]] || die "$1 must be a positive integer (got '$2')"; }
nonneg() { [[ $2 =~ ^[0-9]+$ ]] || die "$1 must be a non-negative integer (got '$2')"; }

case $stage in
    smoke) def_trials=2 def_warmup=1 ;;
    compute) def_trials=3 def_warmup=1 ;;
    io) def_trials=2 def_warmup=1 ;;
esac
trials=${ENC_TRIALS:-$def_trials}; posint ENC_TRIALS "$trials"
warmup=${ENC_WARMUP:-$def_warmup}; nonneg ENC_WARMUP "$warmup"
chunk=${ENC_CHUNK:-1Mi}; to_bytes "$chunk" >/dev/null
lib=${ENC_LIB:-gcrypt}
nodes=${ENC_NODES:-1}; posint ENC_NODES "$nodes"
cleanup=${ENC_CLEANUP:-0}

# --- Run directory -----------------------------------------------------------
run_root=${ENC_RUN_ROOT:-}
if [[ -z $run_root ]]; then
    if [[ -n ${PSCRATCH:-} ]]; then
        run_root=$PSCRATCH/enc-testing
    elif $plan; then
        run_root='$PSCRATCH/enc-testing'
    else
        die "set ENC_RUN_ROOT (PSCRATCH is not set)"
    fi
fi
run_id=${SLURM_JOB_ID:-$(date +%Y%m%dT%H%M%S)}
run_dir=$run_root/$stage-$run_id${ENC_RUN_TAG:+-$ENC_RUN_TAG}
if [[ -e $run_dir ]]; then
    n=2
    while [[ -e $run_dir.$n ]]; do n=$((n + 1)); done
    run_dir=$run_dir.$n
fi

# --- Helpers -----------------------------------------------------------------
quote() { local out; printf -v out '%q ' "$@"; printf '%s' "${out% }"; }
now() { date +%H:%M:%S; }

case_key= key_n=0
new_key() {
    key_n=$((key_n + 1))
    $plan && return 0
    if command -v openssl >/dev/null; then
        case_key=$(openssl rand -hex 32)
    else
        case_key=$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')
    fi
    [[ $case_key =~ ^[0-9a-f]{64}$ ]] || die "key generation failed"
}

# launch N NODES RPN JOBNAME: sets L to the launcher prefix.
launch() {
    local n=$1 nn=$2 rpn=$3 name=$4
    if [[ $launcher == srun ]]; then
        L=(srun -n "$n")
        [[ -n $nn ]] && L+=(-N "$nn")
        [[ -n $rpn ]] && L+=(--ntasks-per-node="$rpn")
        L+=(--cpu-bind="verbose,$cpu_bind" -J "$name")
    else
        L=("$launcher" -n "$n")
    fi
    L+=(${launch_opts[@]+"${launch_opts[@]}"})
}

# step LABEL LOG key|nokey -- COMMAND...: runs COMMAND with output in LOG and
# sets step_rc. With "key", EW_KEY=$case_key is exported to that command only.
# Logs and the plan show only the key's sequence number (<key N>), so a
# readback can be matched to its writer.
step_rc=0
step() {
    local label=$1 log=$2 keymode=$3 t0
    shift 4
    if $plan; then
        printf '    %s%s > %s 2>&1\n' "$([[ $keymode == key ]] && printf 'EW_KEY=<key %d> ' "$key_n")" "$(quote "$@")" "$log"
        step_rc=0
        return 0
    fi
    printf '$ %s%s\n' "$([[ $keymode == key ]] && printf 'EW_KEY=<key %d, not recorded> ' "$key_n")" "$(quote "$@")" > "$log"
    t0=$SECONDS
    set +e
    if [[ $keymode == key ]]; then
        (export EW_KEY=$case_key; exec "$@") >> "$log" 2>&1
    else
        (unset EW_KEY; exec "$@") >> "$log" 2>&1
    fi
    step_rc=$?
    set -e
    printf '# exit=%d elapsed_s=%d\n' "$step_rc" $((SECONDS - t0)) >> "$log"
    printf '[%s]   %-14s exit=%-3d %3ds  %s\n' "$(now)" "$label" "$step_rc" $((SECONDS - t0)) "${log#"$run_dir"/}"
}

# check_rows TSV EXPECTED: sets rows_txt, rows_ok, tsv_bytes.
check_rows() {
    local tsv=$1 want=$2 got
    rows_ok=false tsv_bytes=0
    if [[ -f $tsv ]]; then
        got=$(awk -F'\t' '!/^#/ && $1 != "trial" && NF { n++ } END { print n + 0 }' "$tsv")
        tsv_bytes=$(awk -F'\t' '!/^#/ && $1 != "trial" && NF { s += $6 } END { printf "%.0f", s }' "$tsv")
    else
        got=missing
    fi
    if [[ $got == "$want" ]]; then rows_ok=true; rows_txt="ok($got/$want)"; else rows_txt="BAD($got/$want)"; fi
}

# throughput LOG: mean MiB/s lines from the enc_bench summary.
throughput() {
    awk '/^    (total|enc|io) / && /MiB\/s/ { printf "%s%s=%s", sep, $1, $2; sep = " " } END { if (!sep) printf "-" }' "$1"
}

kept_bytes() { find "$1" -maxdepth 1 -name '*.dat' -printf '%s\n' 2>/dev/null | awk '{ s += $1 } END { printf "%.0f", s }'; }

stage_written=0 stage_kept=0 stage_est=0 failures=0 ncases=0
cases_tsv=$run_dir/cases.tsv

begin_case() {  # NAME EXPECT EST_BYTES
    case_name=$1 case_expect=$2
    ncases=$((ncases + 1))
    stage_est=$((stage_est + $3))
    case_dir=$run_dir/$case_name
    if $plan; then
        printf '\n%s\n  expect: %s\n' "$case_name" "$case_expect"
    else
        mkdir -p -- "$case_dir"
        printf '[%s] case %s\n' "$(now)" "$case_name"
    fi
}

# end_case PASS(true|false) CODES ROWS WRITTEN NOTE
end_case() {
    local pass=$1 codes=$2 rows=$3 written=$4 note=$5 kept result
    case_key=
    $plan && return 0
    kept=$(kept_bytes "$case_dir")
    if [[ $cleanup == 1 ]]; then
        find "$case_dir" -maxdepth 1 -name '*.dat' -delete
        note+=" cleaned"
    fi
    stage_written=$((stage_written + written))
    stage_kept=$((stage_kept + $(kept_bytes "$case_dir")))
    if $pass; then result=PASS; else result=FAIL; failures=$((failures + 1)); fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$case_name" "$case_expect" "$codes" "$rows" \
        "$written" "$kept" "$result" "$note" >> "$cases_tsv"
    printf '[%s]   => %s (%s; rows %s)\n' "$(now)" "$result" "$codes" "$rows"
}

bench_common() {  # sets B: the common enc_bench options
    B=(--chunk-size "$chunk" --trials "$trials" --warmup "$warmup")
}

# case_wv NAME WR VR SUITE LAYOUT LIB TOTAL NODES RPN SYNC(0|1) BATCH VLIBS
# Write with enc_bench (io mode), check rows, then read back with each VLIB.
case_wv() {
    local name=$1 wr=$2 vr=$3 suite=$4 layout=$5 wlib=$6 total=$7 nn=$8 rpn=$9 sync=${10} batch=${11} vlibs=${12}
    local want=$((wr * (trials + warmup))) expect codes pass=true vlib extra=() rows=- written=0
    expect="write=0 rows=$want"
    for vlib in $vlibs; do expect+=" verify-$vlib=0"; done
    begin_case "$name" "$expect" $((total * (trials + warmup)))
    local prefix=$case_dir/data
    [[ $sync == 1 ]] && extra+=(--sync)
    [[ $batch != all ]] && extra+=(--batch-chunks "$batch")
    bench_common
    new_key
    launch "$wr" "$nn" "$rpn" "$name-w"
    step write "$case_dir/write.log" key -- "${L[@]}" "$bench" --mode io --suite "$suite" --lib "$wlib" \
        --layout "$layout" --total-bytes "$total" "${B[@]}" ${extra[@]+"${extra[@]}"} --output "$prefix"
    codes="write=$step_rc"
    if ! $plan; then
        [[ $step_rc == 0 ]] || pass=false
        check_rows "$prefix.results.tsv" "$want"
        rows=$rows_txt written=$tsv_bytes
        $rows_ok || pass=false
    fi
    for vlib in $vlibs; do
        launch "$vr" "$nn" "" "$name-v"
        step "verify-$vlib" "$case_dir/verify-$vlib.log" key -- "${L[@]}" "$verify" --input "$prefix" --lib "$vlib"
        codes+=" verify-$vlib=$step_rc"
        [[ $step_rc == 0 ]] || pass=false
    done
    end_case "$pass" "$codes" "$rows" "$written" "$($plan || throughput "$case_dir/write.log")"
}

# --- Stage: smoke ------------------------------------------------------------
case_missing_key() {
    local r=${ENC_SMOKE_CHECK_RANKS:-2} pass=true
    begin_case check-missing-key "write=2 (EW_KEY unset, message on stderr)" 0
    launch "$r" "$nodes" "" check-missing-key
    bench_common
    step write "$case_dir/write.log" nokey -- "${L[@]}" "$bench" --mode io --suite aes-256-gcm --lib "$lib" \
        --total-bytes 1Mi "${B[@]}" --output "$case_dir/data"
    if ! $plan; then
        [[ $step_rc == 2 ]] && grep -q 'EW_KEY' "$case_dir/write.log" || pass=false
    fi
    end_case "$pass" "write=$step_rc" - 0 ""
}

case_tamper() {
    local r=${ENC_SMOKE_CHECK_RANKS:-2} pass=true codes off=1128 f
    begin_case check-tamper "write=0 rows=$((r * (trials + warmup))) verify=1 (auth_failures=1 after flipping one ciphertext byte)" $((3 * 1048576 * (trials + warmup)))
    launch "$r" "$nodes" "" check-tamper-w
    bench_common
    new_key
    step write "$case_dir/write.log" key -- "${L[@]}" "$bench" --mode io --suite aes-256-gcm --lib "$lib" \
        --layout shared --total-bytes 3Mi "${B[@]}" --output "$case_dir/data"
    codes="write=$step_rc"
    f=$case_dir/data.shared.dat
    if $plan; then
        printf '    flip byte %d of %s (xor 0xff)\n' "$off" "$f"
    else
        [[ $step_rc == 0 && -f $f ]] || pass=false
        if [[ -f $f ]]; then
            local b
            b=$(od -An -tu1 -j "$off" -N1 "$f" | tr -d ' ')
            # shellcheck disable=SC2059
            printf "$(printf '\\%03o' $((b ^ 255)))" | dd of="$f" bs=1 seek="$off" count=1 conv=notrunc status=none
            printf 'flipped byte %d of %s: %d -> %d\n' "$off" "$f" "$b" $((b ^ 255)) >> "$case_dir/write.log"
        fi
    fi
    launch "$r" "$nodes" "" check-tamper-v
    step verify "$case_dir/verify.log" key -- "${L[@]}" "$verify" --input "$case_dir/data" --lib "$lib"
    codes+=" verify=$step_rc"
    local rows=- written=0
    if ! $plan; then
        [[ $step_rc == 1 ]] && grep -q 'auth_failures=1 ' "$case_dir/verify.log" || pass=false
        check_rows "$case_dir/data.results.tsv" $((r * (trials + warmup)))
        rows=$rows_txt written=$tsv_bytes
        $rows_ok || pass=false
    fi
    end_case "$pass" "$codes" "$rows" "$written" ""
}

case_rerun() {
    local r=${ENC_SMOKE_CHECK_RANKS:-2} pass=true codes want
    want=$((r * (trials + warmup)))
    begin_case check-rerun-same-prefix "write1=0 (3Mi) write2=0 (1Mi, new key) rows=$want,$want verify=0" $(((3 + 1) * 1048576 * (trials + warmup)))
    bench_common
    launch "$r" "$nodes" "" check-rerun-w1
    new_key
    step write1 "$case_dir/write1.log" key -- "${L[@]}" "$bench" --mode io --suite aes-256-gcm --lib "$lib" \
        --layout shared --total-bytes 3Mi "${B[@]}" --output "$case_dir/data" --results "$case_dir/write1.results.tsv"
    codes="write1=$step_rc"
    local written1=0 rows1=
    if ! $plan; then
        [[ $step_rc == 0 ]] || pass=false
        check_rows "$case_dir/write1.results.tsv" "$want"
        rows1=$rows_txt written1=$tsv_bytes
        $rows_ok || pass=false
    fi
    launch "$r" "$nodes" "" check-rerun-w2
    new_key
    step write2 "$case_dir/write2.log" key -- "${L[@]}" "$bench" --mode io --suite aes-256-gcm --lib "$lib" \
        --layout shared --total-bytes 1Mi "${B[@]}" --output "$case_dir/data"
    codes+=" write2=$step_rc"
    local rows=- written=0
    if ! $plan; then
        [[ $step_rc == 0 ]] || pass=false
        check_rows "$case_dir/data.results.tsv" "$want"
        rows="$rows1,$rows_txt" written=$((written1 + tsv_bytes))
        $rows_ok || pass=false
    fi
    launch "$r" "$nodes" "" check-rerun-v
    step verify "$case_dir/verify.log" key -- "${L[@]}" "$verify" --input "$case_dir/data" --lib "$lib"
    codes+=" verify=$step_rc"
    $plan || [[ $step_rc == 0 ]] || pass=false
    end_case "$pass" "$codes" "$rows" "$written" ""
}

case_abort() {
    local r=${ENC_SMOKE_CHECK_RANKS:-2} pass=true msg='enc_bench: rank 0: ERROR: writing results file /dev/full failed'
    begin_case check-abort-forwarded "run!=0 and log has '$msg' (MPI_Abort path)" 0
    launch "$r" "$nodes" "" check-abort
    bench_common
    new_key
    step run "$case_dir/run.log" key -- "${L[@]}" "$bench" --mode compute --suite aes-256-gcm --lib "$lib" \
        --total-bytes 4Mi "${B[@]}" --output "$case_dir/data" --results /dev/full
    if ! $plan; then
        [[ $step_rc != 0 ]] && grep -qF "$msg" "$case_dir/run.log" || pass=false
    fi
    end_case "$pass" "run=$step_rc" - 0 ""
}

stage_smoke() {
    local total pairs pair wr vr suite layout npair
    total=$(to_bytes "${ENC_SMOKE_BYTES:-67121234}")
    pairs=${ENC_SMOKE_PAIRS:-1:2 8:3}
    for pair in $pairs; do
        [[ $pair =~ ^([1-9][0-9]*):([1-9][0-9]*)$ ]] || die "ENC_SMOKE_PAIRS entry '$pair' is not W:V"
        wr=${BASH_REMATCH[1]} vr=${BASH_REMATCH[2]}
        for suite in ${ENC_SMOKE_SUITES:-none aes-256-gcm chacha20-poly1305}; do
            for layout in ${ENC_SMOKE_LAYOUTS:-shared per-rank}; do
                case_wv "wv-w$wr-v$vr-$suite-$layout-$lib" "$wr" "$vr" "$suite" "$layout" "$lib" \
                    "$total" "$nodes" "" 0 all "$lib"
            done
        done
    done
    npair=${ENC_SMOKE_NETTLE_PAIR:-${pairs##* }}
    [[ $npair =~ ^([1-9][0-9]*):([1-9][0-9]*)$ ]] || die "ENC_SMOKE_NETTLE_PAIR '$npair' is not W:V"
    wr=${BASH_REMATCH[1]} vr=${BASH_REMATCH[2]}
    # Nettle writes, read back with Nettle and cross-checked with Libgcrypt.
    case_wv "wv-w$wr-v$vr-aes-256-gcm-shared-nettle" "$wr" "$vr" aes-256-gcm shared nettle \
        "$total" "$nodes" "" 0 all "nettle gcrypt"
    case_wv "wv-w$wr-v$vr-chacha20-poly1305-per-rank-nettle" "$wr" "$vr" chacha20-poly1305 per-rank nettle \
        "$total" "$nodes" "" 0 all "nettle gcrypt"
    case_missing_key
    case_tamper
    case_rerun
    case_abort
}

# --- Stage: compute ----------------------------------------------------------
stage_compute() {
    local per_rank n suite batch total name want pass codes extra rows written
    per_rank=$(to_bytes "${ENC_COMPUTE_BYTES_PER_RANK:-1Gi}")
    for n in ${ENC_COMPUTE_RANKS:-1 8 32 64 128}; do
        posint "ENC_COMPUTE_RANKS entry" "$n"
        for batch in ${ENC_COMPUTE_BATCH_CHUNKS:-all}; do
            [[ $batch == all ]] || posint "ENC_COMPUTE_BATCH_CHUNKS entry" "$batch"
            for suite in ${ENC_COMPUTE_SUITES:-aes-256-gcm chacha20-poly1305}; do
                total=$((n * per_rank))
                name="compute-n$n-$suite-$lib-b$batch"
                want=$((n * (trials + warmup)))
                pass=true extra=() rows=- written=0
                [[ $batch != all ]] && extra=(--batch-chunks "$batch")
                begin_case "$name" "probe=0 compute=0 rows=$want" 0
                launch "$n" "$nodes" "" "$name-probe"
                step probe "$case_dir/binding.txt" nokey -- "${L[@]}" bash "$probe"
                codes="probe=$step_rc"
                $plan || [[ $step_rc == 0 ]] || pass=false
                bench_common
                new_key
                launch "$n" "$nodes" "" "$name"
                step compute "$case_dir/compute.log" key -- "${L[@]}" "$bench" --mode compute --suite "$suite" \
                    --lib "$lib" --total-bytes "$total" "${B[@]}" ${extra[@]+"${extra[@]}"} --output "$case_dir/data"
                codes+=" compute=$step_rc"
                if ! $plan; then
                    [[ $step_rc == 0 ]] || pass=false
                    check_rows "$case_dir/data.results.tsv" "$want"
                    rows=$rows_txt
                    $rows_ok || pass=false
                fi
                end_case "$pass" "$codes" "$rows" 0 "$($plan || throughput "$case_dir/compute.log")"
            done
        done
    done
}

# --- Stage: io ---------------------------------------------------------------
stage_io() {
    local io_nodes rpn per_rank wr vr suite layout batch
    io_nodes=${ENC_IO_NODES:-${SLURM_JOB_NUM_NODES:-1}}; posint ENC_IO_NODES "$io_nodes"
    rpn=${ENC_IO_RANKS_PER_NODE:-8}; posint ENC_IO_RANKS_PER_NODE "$rpn"
    per_rank=$(to_bytes "${ENC_IO_BYTES_PER_RANK:-256Mi}")
    batch=${ENC_IO_BATCH_CHUNKS:-all}
    [[ $batch == all ]] || posint ENC_IO_BATCH_CHUNKS "$batch"
    wr=$((io_nodes * rpn))
    vr=${ENC_IO_VERIFY_RANKS:-$wr}; posint ENC_IO_VERIFY_RANKS "$vr"
    local io_rpn=$rpn
    [[ $launcher == srun ]] || io_rpn=
    for suite in ${ENC_IO_SUITES:-none aes-256-gcm chacha20-poly1305}; do
        for layout in ${ENC_IO_LAYOUTS:-shared per-rank}; do
            case_wv "io-N$io_nodes-n$wr-$suite-$layout-$lib" "$wr" "$vr" "$suite" "$layout" "$lib" \
                $((wr * per_rank)) "$io_nodes" "$io_rpn" 1 "$batch" "$lib"
        done
    done
}

# --- Run -----------------------------------------------------------------------
human() { awk -v b="$1" 'BEGIN { printf "%.2f GiB", b / 1073741824 }'; }

print_header() {
    printf '== enc-testing %s stage%s ==\n' "$stage" "$($plan && printf ' (plan: nothing is run or created)')"
    printf 'repo=%s\nbinaries=%s\nlauncher=%s cpu_bind=%s extra=%s\nrun_dir=%s\ntrials=%s warmup=%s chunk=%s lib=%s\n' \
        "$repo" "$bin_dir" "$launcher" "$([[ $launcher == srun ]] && printf 'verbose,%s' "$cpu_bind" || printf n/a)" \
        "${ENC_LAUNCH_OPTS:-none}" "$run_dir" "$trials" "$warmup" "$chunk" "$lib"
}
$plan && print_header

if ! $plan; then
    mkdir -p -- "$run_dir"
    # Copy all output to job.log. On exit, restore the original stdout and
    # stderr so tee sees EOF, and wait for it, so the summary is not cut off
    # when Slurm ends the job.
    exec 3>&1 4>&2
    exec > >(tee -a "$run_dir/job.log") 2>&1
    tee_pid=$!
    # The exit status line is read by collect.sh.
    trap 'rc=$?; printf "== job.sh exit status: %d ==\n" "$rc" || true; exec 1>&3 2>&4; wait "$tee_pid" 2>/dev/null; exit "$rc"' EXIT
    print_header
    printf 'case\texpect\texit_codes\trows\tbytes_written\tdata_bytes\tresult\tnote\n' > "$cases_tsv"
    # Run environment. EW_KEY is unset above; filter it anyway.
    if [[ -f $build_info ]]; then cp -- "$build_info" "$run_dir/build-info.txt"
    else printf 'build-info.txt not found at %s\n' "$build_info" > "$run_dir/build-info.txt"; fi
    { type module >/dev/null 2>&1 && module list 2>&1 || echo 'module: not available'; } > "$run_dir/modules.txt"
    if command -v srun >/dev/null; then srun --version > "$run_dir/launcher-version.txt" 2>&1 || true
    else "$launcher" --version > "$run_dir/launcher-version.txt" 2>&1 || true; fi
    if [[ -n ${SLURM_JOB_NODELIST:-} ]] && command -v scontrol >/dev/null; then
        scontrol show hostnames "$SLURM_JOB_NODELIST" > "$run_dir/nodes.txt" 2>&1 || true
    else
        hostname > "$run_dir/nodes.txt"
    fi
    { lscpu 2>&1 || true; } > "$run_dir/lscpu.txt"
    env | grep -v '^EW_KEY=' | sort > "$run_dir/job-env.txt" || true
    {
        printf 'stage=%s\nrepo=%s\nrepo_revision=%s\n' "$stage" "$repo" "$(git -C "$repo" rev-parse HEAD 2>/dev/null || echo unknown)"
        printf 'repo_status=%s\n' "$(git -C "$repo" status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d ' ') modified tracked files"
        printf 'binaries=%s\nlauncher=%s\ncpu_bind=%s\nlaunch_opts=%s\n' "$bin_dir" "$launcher" "$cpu_bind" "${ENC_LAUNCH_OPTS:-}"
        printf 'trials=%s\nwarmup=%s\nchunk=%s\nlib=%s\nnodes=%s\ncleanup=%s\n' "$trials" "$warmup" "$chunk" "$lib" "$nodes" "$cleanup"
        env | grep '^ENC_' | sort || true
    } > "$run_dir/config.txt"
fi

case $stage in
    smoke) stage_smoke ;;
    compute) stage_compute ;;
    io) stage_io ;;
esac

if $plan; then
    printf '\n%d cases. Estimated payload bytes written (all trials, excl. tags/headers): %s (%s)\n' \
        "$ncases" "$stage_est" "$(human "$stage_est")"
    exit 0
fi

printf '\n== %s summary: %d cases, %d failed ==\n' "$stage" "$ncases" "$failures"
column -t -s $'\t' "$cases_tsv" 2>/dev/null || cat "$cases_tsv"
printf 'bytes written by enc_bench (all trials, from TSVs): %s (%s)\n' "$stage_written" "$(human "$stage_written")"
printf 'data bytes still on disk: %s (%s)%s\n' "$stage_kept" "$(human "$stage_kept")" \
    "$([[ $cleanup == 1 ]] || printf '; ENC_CLEANUP=1 deletes them per case')"
printf 'run dir: %s\n' "$run_dir"
if [[ -n ${SLURM_JOB_ID:-} ]]; then
    printf 'reconcile: sacct -j %s --format=JobID%%20,JobName%%50,State,ExitCode,Elapsed,NNodes,NTasks\n' "$SLURM_JOB_ID"
else
    printf 'reconcile: not in Slurm (launcher %s); no sacct record\n' "$launcher"
fi
((failures == 0))
