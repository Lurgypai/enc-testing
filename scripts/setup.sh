#!/usr/bin/env bash
# Build and install enc_wrapper (from the enc_wrapper/ submodule) and the
# raw encryption benchmark (bench/: enc_bench, enc_verify). See AGENTS.md.
#
# Usage: scripts/setup.sh [--profile local|perlmutter] [--jobs N] [--clean] [--test]
#
# Environment overrides:
#   ENC_WRAPPER_ENABLE_NETTLE  ON|OFF. Default: ON if pkg-config finds nettle.
#   PKG_CONFIG_PATH            Point at custom libgcrypt/gpg-error/nettle installs.
#   CC                         C compiler (perlmutter defaults to Cray cc).
#   ENC_WRAPPER_SOURCE_DIR     enc_wrapper checkout. Default: <repo>/enc_wrapper.
#   SETUP_ROOT                 Setup tree. Default: <repo>/.setup.
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

profile=local
jobs=
clean=false
run_tests=false
while (($#)); do
    case $1 in
        --profile) profile=${2:?--profile requires a value}; shift 2 ;;
        --jobs) jobs=${2:?--jobs requires a value}; shift 2 ;;
        --clean) clean=true; shift ;;
        --test) run_tests=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown option: $1. See --help." ;;
    esac
done

case $profile in
    local)
        jobs=${jobs:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}
        ;;
    perlmutter)
        # Perlmutter hook. Untested from this project. The module names below
        # are the ones used by ../alternate-dml-testing/scripts/profiles/perlmutter.sh;
        # TODO: verify on Perlmutter, and check whether Cray provides
        # libgcrypt/gpg-error/nettle .pc files or they must be installed locally.
        # module load cpu PrgEnv-gnu cray-mpich
        # module load cmake   # if the default cmake is older than 3.20
        # export CRAYPE_LINK_TYPE=dynamic
        export CC=${CC:-cc}  # Cray compiler wrapper; MPICC is not needed for the wrapper itself
        jobs=${jobs:-8}
        ;;
    *) die "Unknown profile: $profile. Use local or perlmutter." ;;
esac
[[ $jobs =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer."

for tool in cmake pkg-config git; do
    command -v -- "$tool" >/dev/null || die "Required command not found: $tool"
done
if $run_tests; then
    command -v ctest >/dev/null || die "Required command not found: ctest"
fi

source_dir=${ENC_WRAPPER_SOURCE_DIR:-$repo_dir/enc_wrapper}
setup_root=${SETUP_ROOT:-$repo_dir/.setup}
profile_dir="$setup_root/$profile"
build_dir="$profile_dir/build/enc_wrapper"
bench_build_dir="$profile_dir/build/bench"
install_dir="$profile_dir/install"
info_file="$profile_dir/build-info.txt"

[[ -f $source_dir/wrapper/CMakeLists.txt ]] || \
    die "enc_wrapper source not found at $source_dir. Run: git submodule update --init enc_wrapper"

# --- Crypto dependencies -------------------------------------------------
# Missing libraries are reported, never downloaded (AGENTS.md: the user
# decides how to install missing dependencies).
missing=()
if ! pkg-config --exists 'libgcrypt >= 1.8'; then
    missing+=("libgcrypt >= 1.8 (found: $(pkg-config --modversion libgcrypt 2>/dev/null || echo none))")
fi
gpg_error_min=1.0
if pkg-config --exists 'libgcrypt >= 1.11'; then
    gpg_error_min=1.49  # libgcrypt 1.11.x requires libgpg-error >= 1.49
fi
if ! pkg-config --exists "gpg-error >= $gpg_error_min"; then
    missing+=("gpg-error >= $gpg_error_min (>= 1.49 for libgcrypt 1.11.x; found: $(pkg-config --modversion gpg-error 2>/dev/null || echo none))")
fi
if ((${#missing[@]})); then
    printf 'ERROR: Missing required libraries for enc_wrapper (Libgcrypt backend):\n' >&2
    printf '  - %s\n' "${missing[@]}" >&2
    printf 'Install development packages (headers + .pc files) or add a custom install to PKG_CONFIG_PATH, then rerun.\n' >&2
    exit 1
fi

if [[ -n ${ENC_WRAPPER_ENABLE_NETTLE:-} ]]; then
    nettle=${ENC_WRAPPER_ENABLE_NETTLE^^}
    [[ $nettle == ON || $nettle == OFF ]] || die "ENC_WRAPPER_ENABLE_NETTLE must be ON or OFF."
    if [[ $nettle == ON ]] && ! pkg-config --exists nettle; then
        die "ENC_WRAPPER_ENABLE_NETTLE=ON but pkg-config cannot find nettle."
    fi
elif pkg-config --exists nettle; then
    nettle=ON
else
    nettle=OFF
fi

# Resolve the library file in a pkg-config package's libdir (shared first).
pc_library() {
    local package=$1 name=$2 libdir candidate
    libdir=$(pkg-config --variable=libdir "$package")
    for candidate in "$libdir/lib$name.so" "$libdir/lib$name.a"; do
        if [[ -e $candidate ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    die "Cannot find lib$name in $libdir (from pkg-config $package)."
}

# The wrapper's Find modules search default paths and only take
# GCRYPT_ROOT_DIR/GPG_ERROR_ROOT_DIR/NETTLE_ROOT_DIR as hints, so a custom
# install could mix with system headers or libraries. Pin the exact paths
# pkg-config selected (same purpose as the sibling's
# scripts/cmake/crypto-dependencies helper, without a separate CMake project).
# The same pins are passed to bench/, whose find_package(enc_wrapper) runs
# the installed copies of these Find modules.
crypto_args=(
    -DGCRYPT_INCLUDE_DIR="$(pkg-config --variable=includedir libgcrypt)"
    -DGCRYPT_LIBRARY="$(pc_library libgcrypt gcrypt)"
    -DGPG_ERROR_INCLUDE_DIR="$(pkg-config --variable=includedir gpg-error)"
    -DGPG_ERROR_LIBRARY="$(pc_library gpg-error gpg-error)"
)
if [[ $nettle == ON ]]; then
    crypto_args+=(
        -DNETTLE_INCLUDE_DIR="$(pkg-config --variable=includedir nettle)"
        -DNETTLE_LIBRARY="$(pc_library nettle nettle)"
    )
fi
cmake_args=(
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$install_dir"
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON
    -DENC_WRAPPER_ENABLE_GCRYPT=ON
    -DENC_WRAPPER_ENABLE_NETTLE="$nettle"
    -DBUILD_TESTING="$($run_tests && echo ON || echo OFF)"
    "${crypto_args[@]}"
)

# --- Build enc_wrapper ---------------------------------------------------
if $clean; then
    rm -rf -- "$build_dir" "$bench_build_dir" "$install_dir"
fi
mkdir -p -- "$build_dir" "$install_dir"

cmake -S "$source_dir/wrapper" -B "$build_dir" "${cmake_args[@]}"
cmake --build "$build_dir" --parallel "$jobs"
cmake --install "$build_dir"

# --- Revisions ---------------------------------------------------------
revision=$(git -C "$source_dir" rev-parse HEAD)
if [[ -n $(git -C "$source_dir" status --porcelain --untracked-files=no) ]]; then
    revision_state=dirty
else
    revision_state=clean
fi
# bench/ lives in this repository. Untracked files count as dirty here,
# since new bench sources change the build. A repo with no commits yet has
# no revision.
if bench_revision=$(git -C "$repo_dir" rev-parse --verify -q HEAD); then :; else
    bench_revision=none
fi
if [[ $bench_revision == none ]]; then
    bench_state="no-commits"
elif [[ -n $(git -C "$repo_dir" status --porcelain --untracked-files=all -- bench) ]]; then
    bench_state=dirty
else
    bench_state=clean
fi

# --- Build bench/ --------------------------------------------------------
bench_args=(
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$install_dir"
    -DCMAKE_PREFIX_PATH="$install_dir"
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON
    -DENC_BENCH_REVISION="$bench_revision ($bench_state)"
    -DENC_WRAPPER_REVISION="$revision ($revision_state)"
    "${crypto_args[@]}"
)
mkdir -p -- "$bench_build_dir"
cmake -S "$repo_dir/bench" -B "$bench_build_dir" "${bench_args[@]}"
cmake --build "$bench_build_dir" --parallel "$jobs"
cmake --install "$bench_build_dir"

# --- Record build info ---------------------------------------------------
nettle_version=disabled
if [[ $nettle == ON ]]; then
    nettle_version=$(pkg-config --modversion nettle)
fi
compiler=$(sed -n 's/^CMAKE_C_COMPILER:[A-Z]*=//p' "$build_dir/CMakeCache.txt")
{
    printf 'profile=%s\n' "$profile"
    printf 'date=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'enc_wrapper_revision=%s\n' "$revision"
    printf 'enc_wrapper_worktree=%s\n' "$revision_state"
    printf 'enc_wrapper_source=%s\n' "$source_dir"
    printf 'libgcrypt=%s (%s)\n' "$(pkg-config --modversion libgcrypt)" "$(pkg-config --variable=prefix libgcrypt)"
    printf 'gpg-error=%s (%s)\n' "$(pkg-config --modversion gpg-error)" "$(pkg-config --variable=prefix gpg-error)"
    printf 'nettle=%s\n' "$nettle_version"
    printf 'c_compiler=%s\n' "$compiler"
    printf 'cmake=%s\n' "$(cmake --version | sed -n '1s/^cmake version //p')"
    printf 'build_dir=%s\n' "$build_dir"
    printf 'install_prefix=%s\n' "$install_dir"
    printf 'bench_revision=%s\n' "$bench_revision"
    printf 'bench_worktree=%s\n' "$bench_state"
    printf 'bench_source=%s\n' "$repo_dir/bench"
    printf 'bench_build_dir=%s\n' "$bench_build_dir"
    printf 'mpi_c_compiler=%s\n' "$(sed -n 's/^MPI_C_COMPILER:[A-Z]*=//p' "$bench_build_dir/CMakeCache.txt")"
    printf 'bench_binaries=%s\n' "$install_dir/bin/enc_bench $install_dir/bin/enc_verify"
} > "$info_file"

# --- Optional tests ------------------------------------------------------
if $run_tests; then
    export LD_LIBRARY_PATH="$build_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    if ! ctest --test-dir "$build_dir" -N | grep -q 'Test *#'; then
        die "enc_wrapper $revision registers no CTests (wrapper/CMakeLists.txt has no include(CTest)/add_test). Build and install succeeded; see $info_file."
    fi
    ctest --test-dir "$build_dir" --output-on-failure --no-tests=error
fi

printf '\n== enc_wrapper + bench setup complete (%s) ==\n' "$profile"
cat "$info_file"
printf 'build_info=%s\n' "$info_file"
