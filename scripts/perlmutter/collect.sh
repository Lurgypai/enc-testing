#!/usr/bin/env bash
#
# Collect everything a job.sh run produced into one text report and one
# tarball. See scripts/perlmutter/README.md.
#
# Usage:
#   scripts/perlmutter/collect.sh [options] ID [ID...]
#   scripts/perlmutter/collect.sh [options] --run-dir DIR [--run-dir DIR...]
#
# ID is a Slurm job id, or the timestamp in a local run dir name
# (e.g. 20261221T153303). For each ID it writes
#   OUT/report-ID.txt     the report to paste or attach
#   OUT/report-ID.tar.gz  the report, the .out file, and the run dirs
#                         without *.dat files or large/binary files
#
# Options:
#   --run-dir DIR   use this run dir instead of discovering them (repeatable;
#                   with at most one ID)
#   --out-file F    use this .out file instead of discovering it (with at
#                   most one ID)
#   --root DIR      run root [ENC_RUN_ROOT, else $PSCRATCH/enc-testing]
#   --out DIR       output dir [<run root>/reports]
#   -h, --help
#
# Discovery, for ID under the run root:
#   run dirs   <stage>-ID, <stage>-ID.N, <stage>-ID-TAG, <stage>-ID-TAG.N
#              (all job.sh runs of one job or salloc allocation), plus any
#              run_dir= named in the .out file
#   .out file  <run root>/*-ID.out (the README's -o pattern), then
#              *-ID.out and slurm-ID.out in the job's WorkDir (sacct), the
#              repo dir from config.txt, and the current dir. Without one,
#              each run dir's job.log (the same output) is used.
#
# Environment:
#   ENC_SACCT, ENC_SQUEUE   commands to use [sacct, squeue]; set empty to skip
#   ENC_COLLECT_MAX_FILE    per-file cap in the tarball, bytes [4194304];
#                           larger text files are cut to head and tail
#   ENC_COLLECT_FULL_OUT    largest .out shown in full in the report [65536]
#
# Read-only on the run dirs. Every run of 64 or more hex characters is
# replaced with <REDACTED-HEX> in the report and in every file in the
# tarball (keys are 64 hex; git revisions are 40 and are kept).
set -euo pipefail
export LC_ALL=C
shopt -s nullglob
# Never let a key reach the output, even by accident.
unset EW_KEY

die() { printf 'ERROR: collect.sh: %s\n' "$*" >&2; exit 2; }
warn() { printf 'WARNING: collect.sh: %s\n' "$*" >&2; }
usage() { awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "${BASH_SOURCE[0]}"; }

redact_re='[0-9A-Fa-f]{64,}'
redact() { sed -E "s/$redact_re/<REDACTED-HEX>/g"; }

# --- Arguments -----------------------------------------------------------
ids=() opt_dirs=() opt_out_file= opt_root= opt_outdir=
while (($#)); do
    case $1 in
        --run-dir) (($# >= 2)) || die "--run-dir needs a directory"; opt_dirs+=("$2"); shift ;;
        --out-file) (($# >= 2)) || die "--out-file needs a file"; opt_out_file=$2; shift ;;
        --root) (($# >= 2)) || die "--root needs a directory"; opt_root=$2; shift ;;
        --out) (($# >= 2)) || die "--out needs a directory"; opt_outdir=$2; shift ;;
        -h|--help) usage; exit 0 ;;
        -*) die "unknown option '$1'" ;;
        *) [[ $1 =~ ^[A-Za-z0-9_.+]+$ ]] || die "bad ID '$1'"; ids+=("$1") ;;
    esac
    shift
done
((${#ids[@]} || ${#opt_dirs[@]})) || { usage >&2; die "no ID or --run-dir given"; }
if ((${#ids[@]} > 1)) && [[ ${#opt_dirs[@]} -gt 0 || -n $opt_out_file ]]; then
    die "--run-dir and --out-file need a single ID"
fi
for d in ${opt_dirs[@]+"${opt_dirs[@]}"}; do [[ -d $d ]] || die "run dir $d does not exist"; done
[[ -z $opt_out_file || -f $opt_out_file ]] || die ".out file $opt_out_file does not exist"

root=${opt_root:-${ENC_RUN_ROOT:-}}
if [[ -z $root && -n ${PSCRATCH:-} ]]; then root=$PSCRATCH/enc-testing; fi
if [[ -z $root && ${#opt_dirs[@]} -eq 0 ]]; then
    die "set ENC_RUN_ROOT or --root (PSCRATCH is not set)"
fi
outdir=${opt_outdir:-}
if [[ -z $outdir ]]; then
    [[ -n $root ]] || die "give --out (no run root)"
    outdir=$root/reports
fi
mkdir -p -- "$outdir"
outdir=$(cd -- "$outdir" && pwd -P)

max_file=${ENC_COLLECT_MAX_FILE:-4194304}
full_out_cap=${ENC_COLLECT_FULL_OUT:-65536}
[[ $max_file =~ ^[1-9][0-9]*$ ]] || die "ENC_COLLECT_MAX_FILE must be a positive integer"
[[ $full_out_cap =~ ^[0-9]+$ ]] || die "ENC_COLLECT_FULL_OUT must be a non-negative integer"
sacct_cmd=${ENC_SACCT-sacct}
squeue_cmd=${ENC_SQUEUE-squeue}
have_sacct=false have_squeue=false
[[ -n $sacct_cmd ]] && command -v "$sacct_cmd" >/dev/null 2>&1 && have_sacct=true
[[ -n $squeue_cmd ]] && command -v "$squeue_cmd" >/dev/null 2>&1 && have_squeue=true

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
collector_rev=$(git -C "$script_dir" rev-parse HEAD 2>/dev/null || echo unknown)

tmp=$(mktemp -d "${TMPDIR:-/tmp}/enc-collect.XXXXXX")

# --- Error handling ------------------------------------------------------------
# Any failing command, including one inside $(...), <(...), or a pipeline
# (errtrace makes subshells inherit the ERR trap), is logged to
# $tmp/failures and to the real stderr. The report section runs with
# stdout and stderr redirected to files, and an EXIT trap runs with
# whatever redirection was active when the shell exited, so the original
# stdout and stderr are kept on their own fds and restored in the trap.
# On failure the trap prints the report commands' stderr, writes the
# partial report marked INCOMPLETE, and exits non-zero.
set -E
shopt -s inherit_errexit
exec {out_fd}>&1 {err_fd}>&2
: > "$tmp/failures"
phase= cur_id= raw=$tmp/report.raw report=

on_err() {  # STATUS LINE COMMAND
    local rc=$1 line=$2 cmd=${3%%$'\n'*} where= i msg
    ((${#3} == ${#cmd})) || cmd+=' ...'
    ((${#cmd} <= 160)) || cmd="${cmd:0:160} ..."
    for ((i = 1; i < ${#FUNCNAME[@]}; i++)); do
        [[ ${FUNCNAME[i]} != main ]] || break
        where+=" in ${FUNCNAME[i]} (called at line ${BASH_LINENO[i]})"
    done
    ((BASH_SUBSHELL == 0)) || where+=", inside a subshell (command or process substitution, or pipeline)"
    msg="line $line$where: '$cmd' exited with status $rc"
    printf '%s\n' "$msg" >> "$tmp/failures"
    printf 'ERROR: collect.sh: %s\n' "$msg" | redact >&"$err_fd"
}
trap 'on_err "$?" "$LINENO" "$BASH_COMMAND"' ERR

# write_report [incomplete]: redact $raw (what exists of it) into $report.
# Sets nred (the caller's, if it has a local one).
write_report() {
    [[ -f $raw ]] || : > "$raw"
    nred=$(grep -oE "$redact_re" "$raw" | wc -l || true)
    { if [[ ${1:-} == incomplete ]]; then
          printf '*** INCOMPLETE REPORT: collect.sh failed while writing it. The sections below stop\n'
          printf '*** where it failed and may be wrong. See "Collector errors" at the end. ***\n'
          redact < "$tmp/failures" | sed 's/^/*** error: /'
          printf '\n'
      fi
      redact < "$raw"
      if [[ -s $tmp/report.err ]]; then
          printf '\n\n==== Collector messages ====\n'
          redact < "$tmp/report.err"
      fi
      if [[ ${1:-} == incomplete ]]; then
          printf '\n\n==== Collector errors (INCOMPLETE REPORT) ====\n'
          redact < "$tmp/failures"
      fi
      printf '\n\n==== Redaction ====\n'
      printf 'runs of 64+ hex characters replaced with <REDACTED-HEX>: %d in this report\n' "$nred"
    } > "$report"
}

on_exit() {
    local rc=$?
    set +e; trap - ERR
    exec 1>&"$out_fd" 2>&"$err_fd"
    if [[ -s $tmp/failures || ( $rc -ne 0 && -n $phase ) ]]; then
        ((rc)) || rc=1
        [[ -s $tmp/failures ]] || printf 'exit status %d without a failing command (unset variable or signal?) during the %s phase\n' "$rc" "$phase" >> "$tmp/failures"
        printf 'ERROR: collect.sh: failed during the %s phase of %s\n' "${phase:-setup}" "${cur_id:-(no id)}" >&2
        if [[ -s $tmp/report.err ]]; then
            printf 'collect.sh: stderr of the report commands (last 20 lines):\n' >&2
            tail -n 20 -- "$tmp/report.err" | redact | sed 's/^/    /' >&2
        fi
        case $phase in
            discovery|report)
                write_report incomplete
                printf 'collect.sh: wrote the partial report, marked INCOMPLETE: %s (no tarball)\n' "$report" >&2 ;;
            tarball)
                { printf '\n\n==== INCOMPLETE: collect.sh failed after writing this report; no tarball ====\n'
                  redact < "$tmp/failures"; } >> "$report"
                printf 'collect.sh: the report was written, but the tarball failed: %s (marked INCOMPLETE at the end)\n' "$report" >&2 ;;
            *)
                printf 'collect.sh: no report written\n' >&2 ;;
        esac
    fi
    rm -rf -- "$tmp"
    exit "$rc"
}
trap on_exit EXIT

# --- Helpers -----------------------------------------------------------------
fsize() { stat -c %s -- "$1" 2>/dev/null || echo 0; }
# First "key=value" line's value. awk reads the file itself: no pipe to a
# reader that exits early, which could SIGPIPE the writer under pipefail.
kv() { [[ -f $1 ]] && awk -v k="$2=" 'index($0, k) == 1 { print substr($0, length(k) + 1); exit }' "$1" || true; }
indent() { sed 's/^/    /'; }
section() { printf '\n\n==== %s ====\n' "$*"; }
sub() { printf '\n--- %s ---\n' "$*"; }
is_slurm_id() { [[ $1 =~ ^[0-9]+([_+][0-9]+)?$ ]]; }
is_text() { [[ ! -s $1 ]] || grep -Iq -e '' -- "$1"; }
# out_run_dirs FILE: the run_dir= lines of a job.sh output, resolved.
out_run_dirs() { sed -n 's/^run_dir=//p' "$1" | while IFS= read -r d; do realpath -m -- "$d"; done; }
# same_env DIR1 DIR2: the environment files are identical.
same_env() { local f; for f in modules.txt nodes.txt launcher-version.txt build-info.txt; do cmp -s "$1/$f" "$2/$f" || return 1; done; }

# align FILE: print a tab-separated file with aligned columns. Empty fields
# are kept (column -t would merge adjacent tabs on some versions).
align() {
    awk -F'\t' '
        NR == FNR { for (i = 1; i <= NF; i++) if (length($i) > w[i]) w[i] = length($i); next }
        { line = ""
          for (i = 1; i <= NF; i++) line = line (i < NF ? sprintf("%-" w[i] "s  ", $i) : $i)
          sub(/ +$/, "", line); print line }' "$1" "$1"
}

# show_file FILE [MAXLINES]: print FILE, or its last MAXLINES lines.
show_file() {
    local f=$1 max=${2:-0} n
    if [[ ! -f $f ]]; then printf '(missing: %s)\n' "$f"; return; fi
    n=$(wc -l < "$f")
    if ((max > 0 && n > max)); then
        printf '(last %d of %d lines)\n' "$max" "$n"
        tail -n "$max" -- "$f"
    else
        cat -- "$f"
    fi
}

# summary_part FILE: from the last "== STAGE summary:" line to the end.
summary_part() {
    awk '/^== [a-z]+ summary: / { buf = ""; on = 1 } on { buf = buf $0 "\n" } END { printf "%s", buf }' "$1"
}

exit_line() { [[ -f $1 ]] && grep -E '^== job\.sh exit status: [0-9]+ ==$' "$1" | tail -n 1 | sed -E 's/[^0-9]*([0-9]+).*/\1/' || true; }

# case_counts CASES_TSV: "N pass fail other"
case_counts() {
    awk -F'\t' 'NR > 1 && NF { n++; if ($7 == "PASS") p++; else if ($7 == "FAIL") f++; else o++ }
        END { printf "%d %d %d %d\n", n, p, f, o }' "$1"
}

# norm_binding FILE: rank lines sorted by rank, then other lines (srun
# verbose cpu-bind), with pids masked so identical bindings compare equal.
norm_binding() {
    grep -v -e '^\$ ' -e '^# exit=' -- "$1" | sed -E 's/\[[0-9]+\]/[pid]/g' > "$tmp/nb" || true
    { grep '^rank=' "$tmp/nb" | sort -V; grep -v '^rank=' "$tmp/nb" | sort -V; } || true
}

# throughput_row CASE TSV: one tab-separated row from an enc_bench results file.
throughput_row() {
    awk -F'\t' -v name="$1" '
        /^# [a-z_0-9]+=/ { s = substr($0, 3); k = s; sub(/=.*/, "", k); v = s; sub(/^[^=]*=/, "", v); h[k] = v; next }
        /^#/ || $1 == "trial" || NF < 13 { next }
        $2 == 0 {
            t = $1
            if (!(t in mx)) { nt++; mx[t] = 0; mn[t] = 1e300; me[t] = 0; mi[t] = 0 }
            if ($13 > mx[t]) mx[t] = $13
            if ($13 < mn[t]) mn[t] = $13
            if ($7 > me[t]) me[t] = $7
            if ($12 > mi[t]) mi[t] = $12
        }
        function rate(s) { return s > 0 ? mib / s : 0 }
        END {
            mib = h["total_bytes"] / 1048576
            if (nt == 0) { printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t0\t-\t-\t-\t-\t-\t-\n", name, h["mode"], h["suite"], h["lib"], h["ranks"], h["layout"], h["batch_chunks"]; exit }
            lo = 1e300; hi = 0
            for (t in mx) {
                r = rate(mx[t]); sum += r; if (r < lo) lo = r; if (r > hi) hi = r
                se += rate(me[t]); si += rate(mi[t]); st += mx[t]
                if (mx[t] > 0) sp += (mx[t] - mn[t]) / mx[t]
            }
            tot = sum / nt
            printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%d\t%.1f [%.1f, %.1f]\t%s\t%s\t%.1f\t%.4f\t%.1f\n",
                name, h["mode"], h["suite"], h["lib"], h["ranks"], h["layout"], h["batch_chunks"], nt,
                tot, lo, hi,
                (h["suite"] == "none" ? "-" : sprintf("%.1f", se / nt)),
                (h["mode"] == "io" ? sprintf("%.1f", si / nt) : "-"),
                (h["ranks"] > 0 ? tot / h["ranks"] : 0), st / nt, 100 * sp / nt
        }' "$2"
}

finished_state() {
    case $1 in
        COMPLETED|FAILED|CANCELLED*|TIMEOUT|OUT_OF_MEMORY|NODE_FAIL|PREEMPTED|BOOT_FAIL|DEADLINE|REVOKED) return 0 ;;
        *) return 1 ;;
    esac
}

# --- Discovery -----------------------------------------------------------------
# discover_dirs ID: run dirs under the root, one per line.
discover_dirs() {
    local id=$1 d b
    [[ -n $root && -d $root ]] || return 0
    for d in "$root"/*; do
        [[ -d $d ]] || continue
        b=${d##*/}
        case $b in
            smoke-"$id"|compute-"$id"|io-"$id") ;;
            smoke-"$id"[-.]*|compute-"$id"[-.]*|io-"$id"[-.]*) ;;
            *) continue ;;
        esac
        if [[ -f $d/cases.tsv || -f $d/job.log || -f $d/config.txt ]]; then printf '%s\n' "$d"; fi
    done
}

# sort_dirs: order run dirs by start (config.txt mtime, else dir mtime).
sort_dirs() {
    local d f
    while IFS= read -r d; do
        [[ -n $d ]] || continue
        f=$d/config.txt; [[ -f $f ]] || f=$d
        printf '%s\t%s\n' "$(stat -c %Y -- "$f")" "$d"
    done | sort -n -k1,1 | cut -f2- | awk '!seen[$0]++'
}

# --- One report ------------------------------------------------------------------
any_missing=false

collect_one() {
    local id=$1 dirs=() d outf= sacct_job= sacct_steps= workdir= job_state= squeue_line=
    local cand
    cur_id=$id phase=discovery report=$outdir/report-$id.txt
    rm -f -- "$raw" "$tmp/report.err"
    : > "$tmp/notes"

    # Slurm queries (only for numeric ids).
    local slurm=false sacct_err= squeue_note=
    if is_slurm_id "$id"; then slurm=true; fi
    if $slurm && $have_sacct; then
        if sacct_job=$("$sacct_cmd" -j "$id" -X -n -P \
                -o JobID,JobName,State,ExitCode,Elapsed,Submit,Start,End,NNodes,AllocCPUS,Partition,QOS,NodeList,WorkDir 2> "$tmp/err"); then
            workdir=$(awk -F'|' 'NF { print $14; exit }' <<< "$sacct_job")
            job_state=$(awk -F'|' 'NF { split($3, a, " "); print a[1]; exit }' <<< "$sacct_job")
        else
            sacct_err=$(cat "$tmp/err")
        fi
        sacct_steps=$("$sacct_cmd" -j "$id" -n -P \
            -o JobID,JobName,State,ExitCode,Elapsed,Start,NNodes,NTasks,AllocCPUS,MaxRSS,TotalCPU,NodeList 2> "$tmp/err") \
            || sacct_err+=$(cat "$tmp/err")
    fi
    if $slurm && $have_squeue; then
        squeue_line=$("$squeue_cmd" -h -j "$id" -o '%T|%M|%R' 2>/dev/null) || squeue_line=
        squeue_line=${squeue_line%%$'\n'*}
        if [[ -n $squeue_line ]]; then job_state=${squeue_line%%|*}; fi
    fi

    # .out file.
    if [[ -n $opt_out_file ]]; then
        outf=$opt_out_file
    else
        local cands=()
        [[ -n $root ]] && cands+=("$root"/*-"$id".out "$root/$id.out")
        [[ -n $workdir ]] && cands+=("$workdir"/*-"$id".out "$workdir/slurm-$id.out")
        cands+=("$PWD"/*-"$id".out)
        for cand in ${cands[@]+"${cands[@]}"}; do
            if [[ -f $cand ]]; then
                if [[ -z $outf ]]; then outf=$cand
                elif [[ $(realpath -- "$cand") != "$(realpath -- "$outf")" ]]; then
                    printf 'another .out candidate (not used): %s\n' "$cand" >> "$tmp/notes"
                fi
            fi
        done
    fi
    [[ -n $outf ]] && outf=$(realpath -- "$outf")

    # Run dirs.
    if ((${#opt_dirs[@]})); then
        for d in "${opt_dirs[@]}"; do dirs+=("$(cd -- "$d" && pwd -P)"); done
    else
        {
            discover_dirs "$id"
            if [[ -n $outf ]]; then
                sed -n 's/^run_dir=//p' "$outf" | while IFS= read -r d; do if [[ -d $d ]]; then printf '%s\n' "$d"; fi; done
            fi
        } > "$tmp/dirs"
        while IFS= read -r d; do dirs+=("$(cd -- "$d" && pwd -P)"); done < "$tmp/dirs"
    fi
    if ((${#dirs[@]})); then
        printf '%s\n' "${dirs[@]}" | sort_dirs > "$tmp/dirs.sorted"
        mapfile -t dirs < "$tmp/dirs.sorted"
    fi
    # .out from the repo dir recorded by job.sh (the default sbatch output).
    if [[ -z $outf && ${#dirs[@]} -gt 0 ]] && $slurm; then
        local repo_dir
        repo_dir=$(kv "${dirs[0]}/config.txt" repo)
        for cand in "$repo_dir"/*-"$id".out "$repo_dir/slurm-$id.out"; do
            [[ -n $repo_dir && -f $cand ]] && { outf=$(realpath -- "$cand"); break; }
        done
    fi
    if ((${#dirs[@]} == 0)) && [[ -z $outf ]]; then
        warn "$id: no run dir and no .out file found${root:+ under $root}"
        any_missing=true
    fi

    phase=report
    {
        # 1. Header --------------------------------------------------------
        printf 'enc-testing job report: %s\n' "$id"
        section "1. Header"
        printf 'id:            %s (%s)\n' "$id" "$($slurm && echo 'Slurm job id' || echo 'local run id, not a Slurm job')"
        printf 'collected:     %s on %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(hostname)"
        printf 'collector:     %s (repo revision %s)\n' "${BASH_SOURCE[0]##*/}" "$collector_rev"
        printf 'run root:      %s\n' "${root:-(none)}"
        printf '.out file:     %s\n' "${outf:-none found; job.log of each run dir is used instead}"
        [[ -n $outf ]] && printf '               %s bytes, %s lines\n' "$(fsize "$outf")" "$(wc -l < "$outf")"
        cat "$tmp/notes"
        printf 'run dirs:      %d\n' "${#dirs[@]}"
        for d in ${dirs[@]+"${dirs[@]}"}; do
            local stg started
            stg=$(kv "$d/config.txt" stage); stg=${stg:-${d##*/}}; stg=${stg%%-*}
            started=$( [[ -f $d/config.txt ]] && date -r "$d/config.txt" '+%Y-%m-%d %H:%M:%S %Z' || echo unknown)
            printf '  %-8s %s  (started %s)\n' "$stg" "$d" "$started"
        done
        local prev_bi= prev_cfg=
        for d in ${dirs[@]+"${dirs[@]}"}; do
            sub "revisions and libraries: ${d##*/}"
            local cfg_rev bi=$d/build-info.txt res
            cfg_rev="$(kv "$d/config.txt" repo_revision) ($(kv "$d/config.txt" repo_status))"
            if [[ -n $prev_bi && -f $bi ]] && cmp -s "$bi" "$prev_bi" && [[ $cfg_rev == "$prev_cfg" ]]; then
                printf 'same as the previous run dir\n'
                continue
            fi
            prev_bi=$bi prev_cfg=$cfg_rev
            printf 'repo (job.sh) revision:  %s\n' "$cfg_rev"
            if [[ -f $bi ]]; then
                printf 'bench revision:          %s (%s)\n' "$(kv "$bi" bench_revision)" "$(kv "$bi" bench_worktree)"
                printf 'enc_wrapper revision:    %s (%s)\n' "$(kv "$bi" enc_wrapper_revision)" "$(kv "$bi" enc_wrapper_worktree)"
                printf 'libgcrypt:               %s\n' "$(kv "$bi" libgcrypt)"
                printf 'gpg-error:               %s\n' "$(kv "$bi" gpg-error)"
                printf 'nettle:                  %s\n' "$(kv "$bi" nettle)"
                printf 'profile / build date:    %s / %s\n' "$(kv "$bi" profile)" "$(kv "$bi" date)"
                printf 'compilers:               cc=%s mpicc=%s cmake=%s\n' "$(kv "$bi" c_compiler)" "$(kv "$bi" mpi_c_compiler)" "$(kv "$bi" cmake)"
            else
                printf 'build-info.txt: missing\n'
            fi
            # Revisions baked into the binaries, from one results file.
            res=$(find "$d" -mindepth 2 -maxdepth 2 -name '*.results.tsv' -print -quit 2>/dev/null)
            if [[ -n $res ]]; then
                printf 'binaries (results TSV):  enc_bench %s, enc_wrapper %s, %s\n' \
                    "$(kv "$res" '# enc_bench_revision')" \
                    "$(kv "$res" '# enc_wrapper_revision')" \
                    "$(kv "$res" '# mpi_library' | tr -s ' ')"
                local brev
                brev=$(kv "$res" '# enc_bench_revision'); brev=${brev%%[!0-9a-f]*}
                if [[ -f $bi && -n $brev && $brev != "$(kv "$bi" bench_revision)" ]]; then
                    printf 'WARNING: the binaries report a different bench revision than build-info.txt\n'
                fi
            fi
        done

        # 2. Overall status ----------------------------------------------------
        section "2. Overall status"
        local overall=PASS incomplete=
        if ! $slurm; then
            printf 'Slurm: not a Slurm job id; job state not queried\n'
        else
            if $have_squeue; then
                printf 'squeue: %s\n' "${squeue_line:-not in the queue (finished, or squeue does not know it)}"
            else
                printf 'squeue: not available%s\n' "$([[ -n $squeue_cmd ]] && printf " ('%s' not found)" "$squeue_cmd")"
            fi
            if $have_sacct; then
                if [[ -n $sacct_job ]]; then
                    printf 'sacct job: %s\n' "$(awk -F'|' 'NF { printf "state=%s exit=%s elapsed=%s start=%s end=%s nodes=%s partition=%s qos=%s", $3, $4, $5, $7, $8, $9, $11, $12; exit }' <<< "$sacct_job")"
                else
                    printf 'sacct job: no record%s\n' "${sacct_err:+ ($sacct_err)}"
                fi
            else
                printf 'sacct: not available%s; the job state is unknown\n' "$([[ -n $sacct_cmd ]] && printf " ('%s' not found)" "$sacct_cmd")"
            fi
            if [[ -n $job_state ]] && finished_state "$job_state" && [[ $job_state != COMPLETED ]]; then
                printf '\n*** job ended in state %s ***\n' "$job_state"
                overall=FAIL
            fi
            if [[ -n $job_state ]] && ! finished_state "$job_state"; then
                printf '\n*** WARNING: job state is %s: the job has not finished. Collect again when it ends. ***\n\n' "$job_state"
                incomplete="job $job_state"
            fi
        fi
        local tp=0 tf=0
        printf '\n'
        for d in ${dirs[@]+"${dirs[@]}"}; do
            local c n p f o rc sumline
            printf '%s\n' "${d##*/}"
            if [[ -f $d/cases.tsv ]]; then
                case_counts "$d/cases.tsv" > "$tmp/counts"
                read -r n p f o < "$tmp/counts"
                printf '  cases: %d  PASS: %d  FAIL: %d%s\n' "$n" "$p" "$f" "$( ((o)) && printf '  other: %d' "$o")"
                tp=$((tp + p)) tf=$((tf + f))
                ((f == 0)) || overall=FAIL
                if ((f)); then
                    printf '  FAIL: %s\n' "$(awk -F'\t' 'NR > 1 && $7 == "FAIL" { printf "%s%s", s, $1; s = ", " }' "$d/cases.tsv")"
                fi
            else
                printf '  cases.tsv: missing\n'; overall=FAIL
            fi
            sumline=$( [[ -f $d/job.log ]] && grep -E '^== [a-z]+ summary: ' "$d/job.log" | tail -n 1 || true)
            printf '  summary line: %s\n' "${sumline:-none (the run is still going, or it ended before the summary)}"
            if [[ -z $sumline ]]; then incomplete=${incomplete:-"no summary line in ${d##*/}"}; fi
            rc=$(exit_line "$d/job.log")
            [[ -z $rc && -n $outf ]] && grep -qxF -- "$d" <<< "$(out_run_dirs "$outf")" && rc=$(exit_line "$outf")
            printf '  job.sh exit status: %s\n' "${rc:-not recorded}"
            if [[ -n $rc && $rc != 0 ]]; then overall=FAIL; fi
        done
        if [[ -n $sacct_steps ]]; then
            local brc
            brc=$(awk -F'|' '$1 ~ /\.batch$/ { print $3 " exit=" $4; exit }' <<< "$sacct_steps")
            [[ -n $brc ]] && printf 'batch step (sacct): %s\n' "$brc"
        fi
        ((${#dirs[@]})) || overall=FAIL
        if [[ -n $incomplete && $overall == PASS ]]; then overall=INCOMPLETE; fi
        printf '\nOVERALL: %s (%d PASS, %d FAIL across %d run dirs%s)\n' "$overall" "$tp" "$tf" "${#dirs[@]}" \
            "${incomplete:+; not finished: $incomplete}"

        # 3. sacct ----------------------------------------------------------------
        section "3. sacct"
        if ! $slurm; then
            printf 'skipped: %s is not a Slurm job id\n' "$id"
        elif ! $have_sacct; then
            printf 'sacct not available; skipped. Run on Perlmutter:\n  sacct -j %s --format=JobID%%20,JobName%%60,State,ExitCode,Elapsed,NNodes,NTasks,MaxRSS\n' "$id"
        elif [[ -z $sacct_steps ]]; then
            printf 'sacct returned nothing for %s%s\n' "$id" "${sacct_err:+: $sacct_err}"
        else
            printf 'sacct -j %s -P -o JobID,JobName,State,ExitCode,Elapsed,Start,NNodes,NTasks,AllocCPUS,MaxRSS,TotalCPU,NodeList\n\n' "$id"
            { printf 'JobID|JobName|State|ExitCode|Elapsed|Start|NNodes|NTasks|AllocCPUS|MaxRSS|TotalCPU|NodeList\n'
              printf '%s\n' "$sacct_steps"; } | awk NF | tr '|' '\t' > "$tmp/sacct.tsv"
            align "$tmp/sacct.tsv"
            sub "reconciliation with cases.tsv"
            # cases: name, result, launcher of its run dir
            : > "$tmp/cases.all"
            for d in ${dirs[@]+"${dirs[@]}"}; do
                [[ -f $d/cases.tsv ]] || continue
                awk -F'\t' -v l="$(kv "$d/config.txt" launcher)" -v r="${d##*/}" 'NR > 1 && NF { print $1 "\t" $7 "\t" l "\t" r }' "$d/cases.tsv" >> "$tmp/cases.all"
            done
            # Each step's JobName is its case name, or the case name plus a
            # suffix (-w, -v, -probe, ...). Two check cases use short names.
            awk -F'\t' '
                FILENAME == ARGV[1] { cases[$1] = (cases[$1] == "" || cases[$1] == $2) ? $2 : "MIXED"; launcher[$1] = $3; next }
                FNR == 1 { next }
                {
                    id = $1; name = $2; state = $3; code = $4
                    if (id !~ /\./ || id ~ /\.(batch|extern|interactive)$/) next
                    nsteps++
                    best = ""
                    for (c in cases) if ((name == c || index(name, c "-") == 1) && length(c) > length(best)) best = c
                    if (best == "" && name ~ /^check-rerun-/ && ("check-rerun-same-prefix" in cases)) best = "check-rerun-same-prefix"
                    if (best == "" && name == "check-abort" && ("check-abort-forwarded" in cases)) best = "check-abort-forwarded"
                    if (best != "") seen[best]++
                    bad = (state !~ /^COMPLETED/ || code != "0:0")
                    if (state ~ /^(RUNNING|PENDING)/) { printf "  RUNNING   %-12s %-55s %s\n", id, name, state; nrun++; next }
                    if (!bad) { nok++; next }
                    # A plain non-zero exit (FAILED) in a case that PASSed is an
                    # expected-failure check. In check-abort-forwarded, CANCELLED
                    # (sacct may print "CANCELLED by <uid>") is expected too:
                    # MPI_Abort under srun makes Slurm cancel the step with
                    # SIGTERM (seen as CANCELLED 0:15, launcher rc 143). Any
                    # other state is always flagged.
                    expfail = (state == "FAILED" || (best == "check-abort-forwarded" && state ~ /^CANCELLED( by [0-9]+)?$/))
                    if (best == "") { printf "  FLAG      %-12s %-55s %s exit=%s: no matching case in cases.tsv\n", id, name, state, code; nflag++ }
                    else if (cases[best] == "PASS" && expfail) { printf "  expected  %-12s %-55s %s exit=%s (case %s PASS)\n", id, name, state, code, best; nexp++ }
                    else if (cases[best] == "PASS") { printf "  FLAG      %-12s %-55s %s exit=%s: case %s PASSed, but the step state is unusual\n", id, name, state, code, best; nflag++ }
                    else { printf "  FLAG      %-12s %-55s %s exit=%s: case %s is %s\n", id, name, state, code, best, cases[best]; nflag++ }
                }
                END {
                    for (c in cases) if (!(c in seen)) {
                        if (launcher[c] == "srun") { printf "  FLAG      case %s has no sacct step\n", c; nflag++ }
                        else nolaunch++
                    }
                    if (nolaunch) printf "  note      %d cases ran without srun (launcher not srun), so they have no steps\n", nolaunch
                    printf "\n  steps: %d, completed with exit 0:0: %d, expected failures: %d, running: %d, flagged: %d\n", nsteps, nok, nexp, nrun, nflag
                }' "$tmp/cases.all" "$tmp/sacct.tsv"
        fi

        # 4. .out ---------------------------------------------------------------------
        section "4. Job output (.out)"
        local covered=
        if [[ -n $outf ]]; then
            covered=$(out_run_dirs "$outf")
            printf '%s\n' "$outf"
            local sp osize
            osize=$(fsize "$outf")
            sp=$(summary_part "$outf")
            if [[ -n $sp ]]; then
                sub "summary"
                printf '%s\n' "$sp"
                if ((osize <= full_out_cap)); then
                    sub "full .out ($osize bytes) up to the summary above"
                    awk '/^== [a-z]+ summary: / { exit } { print }' "$outf"
                fi
            elif ((osize <= full_out_cap)); then
                sub "no summary line (the job ended early or is still running): full .out ($osize bytes)"
                cat -- "$outf"
            else
                sub "no summary line (the job ended early or is still running): last 80 lines"
                tail -n 80 -- "$outf"
            fi
            ((osize <= full_out_cap)) || printf '\n(full .out is %s bytes, over the %s-byte cap; it is in the tarball)\n' "$osize" "$full_out_cap"
        else
            printf 'no .out file found; job.log of each run dir follows (same content as the .out).\n'
        fi
        for d in ${dirs[@]+"${dirs[@]}"}; do
            grep -qxF "$d" <<< "$covered" && continue
            local jl=$d/job.log sp
            if [[ ! -f $jl ]]; then sub "${d##*/}/job.log: missing"; continue; fi
            sp=$(summary_part "$jl")
            if [[ -n $sp ]]; then
                sub "${d##*/}/job.log: summary"
                printf '%s\n' "$sp"
            else
                sub "${d##*/}/job.log: no summary line, last 60 lines"
                tail -n 60 -- "$jl"
            fi
        done

        # 5. cases.tsv --------------------------------------------------------------
        section "5. cases.tsv"
        for d in ${dirs[@]+"${dirs[@]}"}; do
            sub "${d##*/}/cases.tsv"
            if [[ -f $d/cases.tsv ]]; then align "$d/cases.tsv"; else printf 'missing\n'; fi
        done

        # 6. FAIL cases ----------------------------------------------------------------
        section "6. Logs of FAIL and unfinished cases"
        local nfail=0
        for d in ${dirs[@]+"${dirs[@]}"}; do
            local name cdir lf
            {
                [[ -f $d/cases.tsv ]] && awk -F'\t' 'NR > 1 && $7 == "FAIL" { print "FAIL\t" $1 }' "$d/cases.tsv"
                # Case dirs with no cases.tsv row: the case was running when
                # the job ended or was killed.
                for cdir in "$d"/*/; do
                    name=${cdir%/}; name=${name##*/}
                    [[ -f $d/cases.tsv ]] && awk -F'\t' -v n="$name" 'NR > 1 && $1 == n { f = 1 } END { exit !f }' "$d/cases.tsv" && continue
                    printf 'UNFINISHED\t%s\n' "$name"
                done
            } > "$tmp/failcases"
            while IFS=$'\t' read -r what name; do
                nfail=$((nfail + 1))
                cdir=$d/$name
                sub "$what: ${d##*/}/$name"
                [[ -d $cdir ]] || { printf 'case dir missing\n'; continue; }
                for lf in "$cdir"/*.log "$cdir"/binding.txt; do
                    [[ -f $lf ]] || continue
                    printf '[%s]\n' "${lf##*/}"
                    show_file "$lf" 40 | indent
                done
            done < "$tmp/failcases"
        done
        ((nfail)) || printf 'none\n'

        # 7. Environment ----------------------------------------------------------------
        section "7. Environment"
        local f prev=
        for d in ${dirs[@]+"${dirs[@]}"}; do
            sub "${d##*/}"
            if [[ -n $prev ]] && same_env "$d" "$prev"; then
                printf 'modules, nodes, launcher version, build-info: same as %s\n' "${prev##*/}"
            else
                printf '[modules.txt]\n';          show_file "$d/modules.txt" 60 | indent
                printf '[nodes.txt]\n';            show_file "$d/nodes.txt" 40 | indent
                printf '[launcher-version.txt]\n'; show_file "$d/launcher-version.txt" 20 | indent
                printf '[build-info.txt]\n';       show_file "$d/build-info.txt" | indent
                printf '[lscpu.txt, excerpt]\n'
                [[ -f $d/lscpu.txt ]] && grep -E '^(Architecture|CPU\(s\)|Model name|Thread|Core|Socket|NUMA)' "$d/lscpu.txt" | indent || true
            fi
            printf '[config.txt]\n'; show_file "$d/config.txt" | indent
            prev=$d
        done
        ((${#dirs[@]})) || printf 'no run dirs\n'

        # 8. Compute and io: binding and throughput ---------------------------------------
        section "8. Binding and throughput (compute and io runs)"
        local nperf=0
        for d in ${dirs[@]+"${dirs[@]}"}; do
            local stg
            stg=$(kv "$d/config.txt" stage)
            [[ $stg == compute || $stg == io ]] || continue
            nperf=$((nperf + 1))
            sub "${d##*/}: launcher=$(kv "$d/config.txt" launcher) cpu_bind=$(kv "$d/config.txt" cpu_bind) launch_opts='$(kv "$d/config.txt" launch_opts)' nodes=$(kv "$d/config.txt" nodes)"
            # Throughput, from each case's results file.
            printf 'case\tmode\tsuite\tlib\tranks\tlayout\tbatch\ttrials\ttotal MiB/s mean [min, max]\tenc MiB/s\tio MiB/s\ttotal MiB/s/rank\tslowest total_s\trank spread %%\n' > "$tmp/tp.tsv"
            local cdir name label res
            for cdir in "$d"/*/; do
                name=${cdir%/}; name=${name##*/}
                for res in "$cdir"*.results.tsv; do
                    [[ -f $res ]] || continue
                    if [[ ${res##*/} == data.results.tsv ]]; then label=$name; else label=$name/${res##*/}; fi
                    throughput_row "$label" "$res" >> "$tmp/tp.tsv"
                done
            done
            printf 'throughput: payload MiB / slowest rank time per measured trial (mean over trials);\n'
            printf 'rank spread: (slowest - fastest rank total_s) / slowest, mean over trials\n\n'
            align "$tmp/tp.tsv"
            # Binding: one copy per distinct binding (pids masked, rank order sorted).
            local bf groups=0
            : > "$tmp/bind.idx"
            for bf in "$d"/*/binding.txt; do
                [[ -f $bf ]] || continue
                norm_binding "$bf" > "$tmp/bind.cur"
                printf '%s\t%s\t%s\n' "$(cksum < "$tmp/bind.cur" | cut -d' ' -f1)" "$(wc -l < "$tmp/bind.cur")" "$bf" >> "$tmp/bind.idx"
            done
            if [[ -s $tmp/bind.idx ]]; then
                local sum lines cases_with
                awk -F'\t' '!seen[$1]++' "$tmp/bind.idx" > "$tmp/bind.groups"
                while IFS=$'\t' read -r sum lines bf; do
                    groups=$((groups + 1))
                    cases_with=$(awk -F'\t' -v s="$sum" '$1 == s { n = $3; sub(/\/binding\.txt$/, "", n); sub(/.*\//, "", n); printf "%s%s", c, n; c = ", " }' "$tmp/bind.idx")
                    printf '\n[binding %d: %s lines; cases: %s]\n' "$groups" "$lines" "$cases_with"
                    printf '%s\n' "$(grep -m1 '^\$ ' "$bf" || true)" | indent
                    norm_binding "$bf" > "$tmp/bind.cur"
                    show_file "$tmp/bind.cur" 300 | indent
                done < "$tmp/bind.groups"
            else
                printf '\nno binding.txt in this run dir\n'
            fi
        done
        ((nperf)) || printf 'no compute or io run dirs\n'
    } > "$raw" 2> "$tmp/report.err"

    # A failure inside $(...) or <(...) does not stop the shell, but it is
    # in $tmp/failures: treat the report as incomplete (see on_exit).
    [[ ! -s $tmp/failures ]] || exit 1

    # Redact, write the report.
    local nred  # set by write_report
    write_report
    phase=tarball
    if [[ -s $tmp/report.err ]]; then
        warn "$id: the report commands wrote to stderr; see \"Collector messages\" in the report"
    fi

    # Tarball: report, .out, run dirs without *.dat, binaries, or big files.
    local stage_dir=$tmp/report-$id tred=0
    rm -rf -- "$stage_dir"; mkdir -p -- "$stage_dir/runs"
    : > "$stage_dir/MANIFEST.txt"
    : > "$tmp/mhead.dirs"
    copy_redacted() {  # SRC DST
        local src=$1 dst=$2 sz half
        mkdir -p -- "$(dirname -- "$dst")"
        if ! is_text "$src"; then
            printf 'skipped (binary): %s (%s bytes)\n' "$src" "$(fsize "$src")" >> "$stage_dir/MANIFEST.txt"
            return
        fi
        sz=$(fsize "$src")
        tred=$((tred + $(grep -oE "$redact_re" -- "$src" | wc -l || true)))
        if ((sz > max_file)); then
            half=$((max_file / 2))
            { head -c "$half" -- "$src"; printf '\n[... collect.sh: %d bytes cut ...]\n' $((sz - 2 * half)); tail -c "$half" -- "$src"; } | redact > "$dst"
            printf 'truncated to head+tail (%s bytes): %s\n' "$sz" "$src" >> "$stage_dir/MANIFEST.txt"
        else
            redact < "$src" > "$dst"
        fi
    }
    cp -- "$report" "$stage_dir/"
    [[ -n $outf ]] && copy_redacted "$outf" "$stage_dir/${outf##*/}"
    local rel src tdir n
    for d in ${dirs[@]+"${dirs[@]}"}; do
        # Two run dirs with the same name (e.g. a copy): keep both.
        tdir=${d##*/} n=2
        while [[ -e $stage_dir/runs/$tdir ]]; do tdir=${d##*/}@$n; n=$((n + 1)); done
        mkdir -p -- "$stage_dir/runs/$tdir"
        printf 'runs/%s = %s\n' "$tdir" "$d" >> "$tmp/mhead.dirs"
        find "$d" -type f -print0 | sort -z > "$tmp/files"
        while IFS= read -r -d '' src; do
            rel=${src#"$d"/}
            case $src in
                *.dat) printf 'excluded (data): %s (%s bytes)\n' "$src" "$(fsize "$src")" >> "$stage_dir/MANIFEST.txt"; continue ;;
            esac
            copy_redacted "$src" "$stage_dir/runs/$tdir/$rel"
        done < "$tmp/files"
    done
    {
        printf 'report-%s.tar.gz, made by collect.sh at %s\n' "$id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'runs of 64+ hex characters redacted in copied files: %d\n' "$tred"
        printf 'per-file cap: %s bytes\n' "$max_file"
        printf 'excluded data files: %d\n' "$(grep -c '^excluded (data)' "$stage_dir/MANIFEST.txt" || true)"
    } > "$tmp/mhead"
    cat "$tmp/mhead" "$tmp/mhead.dirs" "$stage_dir/MANIFEST.txt" > "$tmp/manifest" && mv -- "$tmp/manifest" "$stage_dir/MANIFEST.txt"
    local tarball=$outdir/report-$id.tar.gz
    tar czf "$tarball" -C "$tmp" "report-$id"
    rm -rf -- "$stage_dir"

    printf '%s: %s (%s run dirs, report redactions %d, tarball redactions %d)\n' \
        "$id" "$(sed -n 's/^OVERALL: //p' "$report")" "${#dirs[@]}" "$nred" "$tred"
    printf '  report:  %s\n' "$report"
    printf '  tarball: %s (%s bytes)\n' "$tarball" "$(fsize "$tarball")"
    [[ ! -s $tmp/failures ]] || exit 1
    phase=
}

if ((${#ids[@]} == 0)); then
    # --run-dir only: take the id from the first run dir's name.
    b=$(basename -- "${opt_dirs[0]}")
    if [[ $b =~ ^(smoke|compute|io)-([0-9]+(T[0-9]{6})?) ]]; then ids=("${BASH_REMATCH[2]}")
    else ids=("${b//[^A-Za-z0-9_.+-]/_}"); fi
fi
any_slurm=false
for id in "${ids[@]}"; do is_slurm_id "$id" && any_slurm=true; done
! $any_slurm || $have_sacct || [[ -z $sacct_cmd ]] || warn "'$sacct_cmd' not found; the reports have no sacct section"
for id in "${ids[@]}"; do collect_one "$id"; done
$any_missing && exit 1
exit 0
