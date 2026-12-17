# Perlmutter build and run environment for enc-testing. Source it, do not
# execute it:
#
#   source scripts/perlmutter/env.sh
#
# - Initializes Lmod if `module` is not defined (non-login shells, batch).
# - module load cpu PrgEnv-gnu cray-mpich, plus cmake if the default cmake
#   is missing or older than 3.20.
# - Exports CRAYPE_LINK_TYPE=dynamic MPICH_GPU_SUPPORT_ENABLED=0.
# - Sources ${SETUP_ROOT:-<repo>/.setup}/env.sh if it exists (local crypto
#   libraries built by scripts/setup.sh).
#
# Environment:
#   SETUP_SKIP_MODULES=1   Skip Lmod and all module commands (you prepared
#                          the compiler/MPI environment yourself). The
#                          exports and .setup/env.sh still apply.
#   ENC_ENV_NO_SETUP_ENV=1 Do not source .setup/env.sh (used by setup.sh).
#
# Returns non-zero with an ERROR message on failure. Sourcing it twice is
# harmless (module loads and exports are idempotent, .setup/env.sh adds
# nothing the second time). Safe under set -euo pipefail.

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    printf 'ERROR: source this file instead of running it: source %s\n' "$0" >&2
    exit 1
fi

_enc_pm_cmake_ok() {
    local version
    version=$(cmake --version 2>/dev/null) || return 1
    [[ $version =~ ^cmake\ version\ ([0-9]+)\.([0-9]+) ]] && \
        (( BASH_REMATCH[1] > 3 || (BASH_REMATCH[1] == 3 && BASH_REMATCH[2] >= 20) ))
}

_enc_pm_modules() {
    if ! type module >/dev/null 2>&1; then
        if [[ -n ${LMOD_DIR:-} && -r $LMOD_DIR/../init/bash ]]; then
            source "$LMOD_DIR/../init/bash" || return 1
        elif [[ -r /etc/profile.d/lmod.sh ]]; then
            source /etc/profile.d/lmod.sh || return 1
        elif [[ -r /usr/share/lmod/lmod/init/bash ]]; then
            source /usr/share/lmod/lmod/init/bash || return 1
        fi
    fi
    if ! type module >/dev/null 2>&1; then
        printf '%s\n' "ERROR: scripts/perlmutter/env.sh: the 'module' command (Lmod) is not available." \
            "  Run this on Perlmutter, or set SETUP_SKIP_MODULES=1 if you have prepared the compiler and MPI environment yourself." >&2
        return 1
    fi
    if ! module load cpu PrgEnv-gnu cray-mpich; then
        printf '%s\n' 'ERROR: scripts/perlmutter/env.sh: module load cpu PrgEnv-gnu cray-mpich failed.' >&2
        return 1
    fi
    if ! _enc_pm_cmake_ok; then
        if ! module load cmake || ! _enc_pm_cmake_ok; then
            printf '%s\n' 'ERROR: scripts/perlmutter/env.sh: need cmake >= 3.20; module load cmake did not provide it.' >&2
            return 1
        fi
    fi
    if ! command -v cc >/dev/null 2>&1; then
        printf '%s\n' 'ERROR: scripts/perlmutter/env.sh: Cray cc wrapper not found after module load.' >&2
        return 1
    fi
}

_enc_pm_main() {
    local repo setup_root
    repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P) || return 1
    case ${SETUP_SKIP_MODULES:-0} in
        1|ON|on|true|yes)
            printf '%s\n' 'scripts/perlmutter/env.sh: SETUP_SKIP_MODULES=1, skipping module loads.' >&2 ;;
        0|OFF|off|false|no|'')
            _enc_pm_modules || return 1 ;;
        *)
            printf '%s\n' 'ERROR: scripts/perlmutter/env.sh: SETUP_SKIP_MODULES must be 1 or 0.' >&2
            return 1 ;;
    esac
    export CRAYPE_LINK_TYPE=dynamic MPICH_GPU_SUPPORT_ENABLED=0
    setup_root=${SETUP_ROOT:-$repo/.setup}
    if [[ ${ENC_ENV_NO_SETUP_ENV:-0} != 1 && -f $setup_root/env.sh ]]; then
        source "$setup_root/env.sh" || return 1
    fi
}

# Lmod and Cray init scripts are not written for set -eu; relax the caller's
# shell options while loading and restore them afterwards.
# ($(set +o) would not do: command substitution drops errexit.)
_enc_pm_saved_opts=$-
set +eu
_enc_pm_main
_enc_pm_status=$?
[[ $_enc_pm_saved_opts == *e* ]] && set -e
[[ $_enc_pm_saved_opts == *u* ]] && set -u
unset -f _enc_pm_cmake_ok _enc_pm_modules _enc_pm_main
unset _enc_pm_saved_opts
if (( _enc_pm_status != 0 )); then
    unset _enc_pm_status
    return 1
fi
unset _enc_pm_status
