#!/usr/bin/env bash
# Build and install enc_wrapper (from the enc_wrapper/ submodule) and the
# raw encryption benchmark (bench/: enc_bench, enc_verify). See AGENTS.md.
#
# Usage: scripts/setup.sh [options]
#
# Options:
#   --profile local|perlmutter  Build profile. Default: local.
#   --jobs N                    Parallel build jobs (also used for local deps).
#   --clean                     Remove this profile's enc_wrapper/bench build
#                               and install dirs first. Keeps local deps.
#   --test                      Build and run the enc_wrapper CTests.
#   --local-deps                Build libgpg-error, libgcrypt, and Nettle
#                               locally even if system packages exist.
#   --clean-deps                Remove the local deps (.setup/install,
#                               .setup/source, .setup/env.sh) first.
#   -h, --help                  Show this help.
#
# Crypto libraries: libgcrypt >= 1.8 with gpg-error (>= 1.49 for libgcrypt
# 1.11.x) are required; Nettle is optional (Nettle backend only). Each is
# taken from pkg-config when available. Otherwise setup prints a warning
# and builds a pinned, SHA-256-verified release (libgpg-error 1.56,
# libgcrypt 1.11.2, Nettle 4.0) into one local prefix:
#   .setup/source/   downloaded tarballs, sources, dependency build dirs
#   .setup/install/  bin, include, lib, lib/pkgconfig
# If either libgcrypt or gpg-error is unusable, both are built so the pair
# stays consistent. A finished local build is reused until its pinned
# version changes. enc_wrapper and the bench binaries carry an RPATH to
# .setup/install/lib, so they run without any environment changes.
# When a local dep is used, setup also writes .setup/env.sh, which puts the
# local prefix on PATH, LD_LIBRARY_PATH, PKG_CONFIG_PATH, and
# CMAKE_PREFIX_PATH for other tools:  source .setup/env.sh
# A run that uses no local dep deletes a stale .setup/env.sh.
#
# Environment overrides:
#   ENC_WRAPPER_ENABLE_NETTLE  ON|OFF. Default ON (system Nettle, or a
#                              local build if none). OFF skips Nettle.
#   SETUP_LOCAL_DEPS           1 = same as --local-deps.
#   PKG_CONFIG_PATH            Point at custom libgcrypt/gpg-error/nettle installs.
#   CC                         C compiler (perlmutter defaults to Cray cc).
#   SETUP_SKIP_MODULES         1 = perlmutter profile skips the module loads in
#                              scripts/perlmutter/env.sh (environment prepared
#                              by the caller). Without it, a missing `module`
#                              command is an error.
#   SETUP_DEPS_CC              C compiler for local deps. Default: $CC.
#   ENC_WRAPPER_SOURCE_DIR     enc_wrapper checkout. Default: <repo>/enc_wrapper.
#   SETUP_ROOT                 Setup tree. Default: <repo>/.setup.
set -euo pipefail

repo_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

usage() {
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "${BASH_SOURCE[0]}"
}

profile=local
jobs=
clean=false
clean_deps=false
run_tests=false
case ${SETUP_LOCAL_DEPS:-0} in
    1|ON|on|true|yes) force_local=true ;;
    0|OFF|off|false|no|'') force_local=false ;;
    *) die "SETUP_LOCAL_DEPS must be 1 or 0." ;;
esac
while (($#)); do
    case $1 in
        --profile) profile=${2:?--profile requires a value}; shift 2 ;;
        --jobs) jobs=${2:?--jobs requires a value}; shift 2 ;;
        --clean) clean=true; shift ;;
        --test) run_tests=true; shift ;;
        --local-deps) force_local=true; shift ;;
        --clean-deps) clean_deps=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown option: $1. See --help." ;;
    esac
done

case $profile in
    local)
        jobs=${jobs:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)}
        ;;
    perlmutter)
        # Loads cpu PrgEnv-gnu cray-mpich (and cmake if needed) and exports
        # CRAYPE_LINK_TYPE=dynamic MPICH_GPU_SUPPORT_ENABLED=0. With
        # SETUP_SKIP_MODULES=1 it skips the module commands. .setup/env.sh is
        # not sourced here: this run decides which local deps to use.
        # Perlmutter has no usable system libgcrypt, so the local dependency
        # build below is used for it.
        if ! ENC_ENV_NO_SETUP_ENV=1 source "$repo_dir/scripts/perlmutter/env.sh"; then
            die "Perlmutter environment setup failed (scripts/perlmutter/env.sh, see above). Set SETUP_SKIP_MODULES=1 to prepare the environment yourself."
        fi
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

# Local dependency tree, shared by all profiles of this SETUP_ROOT.
deps_source_dir="$setup_root/source"
deps_prefix="$setup_root/install"
deps_marker_dir="$deps_prefix/share/enc-testing-deps"
env_script="$setup_root/env.sh"

[[ -f $source_dir/wrapper/CMakeLists.txt ]] || \
    die "enc_wrapper source not found at $source_dir. Run: git submodule update --init enc_wrapper"

# --- Pinned local dependency releases ------------------------------------
# SHA-256 of each upstream tarball. Taken from tarballs whose detached
# .sig verified with gpgv: GnuPG releases against
# https://www.gnupg.org/signature_key.asc, Nettle against
# https://ftp.gnu.org/gnu/gnu-keyring.gpg (Niels Moller, F3599FF828C67298).
gpg_error_version=1.56
gpg_error_url="https://www.gnupg.org/ftp/gcrypt/libgpg-error/libgpg-error-$gpg_error_version.tar.bz2"
gpg_error_sha256=82c3d2deb4ad96ad3925d6f9f124fe7205716055ab50e291116ef27975d169c0
gcrypt_version=1.11.2
gcrypt_url="https://www.gnupg.org/ftp/gcrypt/libgcrypt/libgcrypt-$gcrypt_version.tar.bz2"
gcrypt_sha256=6ba59dd192270e8c1d22ddb41a07d95dcdbc1f0fb02d03c4b54b235814330aac
nettle_version=4.0
nettle_url="https://ftp.gnu.org/gnu/nettle/nettle-$nettle_version.tar.gz"
nettle_sha256=3addbc00da01846b232fb3bc453538ea5468da43033f21bb345cb1e9073f5094

if $clean_deps; then
    printf 'Removing local deps: %s %s %s\n' "$deps_prefix" "$deps_source_dir" "$env_script"
    rm -rf -- "$deps_prefix" "$deps_source_dir" "$env_script"
fi

# --- pkg-config views ----------------------------------------------------
# System detection ignores our own prefix, in case .setup/env.sh is sourced.
system_pkg_config_path=
IFS=: read -r -a pc_entries <<< "${PKG_CONFIG_PATH:-}"
for entry in ${pc_entries[@]+"${pc_entries[@]}"}; do
    [[ -z $entry || $entry == "$deps_prefix/lib/pkgconfig" ]] && continue
    system_pkg_config_path+=${system_pkg_config_path:+:}$entry
done
sys_pc() { PKG_CONFIG_PATH=$system_pkg_config_path pkg-config "$@"; }
local_pc() { PKG_CONFIG_PATH='' PKG_CONFIG_LIBDIR="$deps_prefix/lib/pkgconfig" pkg-config "$@"; }
# pc_for system|local PKG-CONFIG-ARGS...
pc_for() {
    local from=$1
    shift
    if [[ $from == local ]]; then local_pc "$@"; else sys_pc "$@"; fi
}
dep_complete() { [[ -f $deps_marker_dir/$1.complete ]]; }

# --- Crypto dependency selection -----------------------------------------
gcrypt_from=system
if $force_local; then
    printf 'Local deps forced (--local-deps / SETUP_LOCAL_DEPS=1).\n'
    gcrypt_from=local
else
    problems=()
    if ! sys_pc --exists 'libgcrypt >= 1.8'; then
        problems+=("libgcrypt (found: $(sys_pc --modversion libgcrypt 2>/dev/null || echo none); required: >= 1.8)")
    fi
    gpg_error_min=1.0
    if sys_pc --exists 'libgcrypt >= 1.11'; then
        gpg_error_min=1.49  # libgcrypt 1.11.x requires libgpg-error >= 1.49
    fi
    if ! sys_pc --exists "gpg-error >= $gpg_error_min"; then
        problems+=("gpg-error (found: $(sys_pc --modversion gpg-error 2>/dev/null || echo none); required: >= $gpg_error_min; >= 1.49 for libgcrypt 1.11.x)")
    fi
    if ((${#problems[@]})); then
        for problem in "${problems[@]}"; do
            warn "Unavailable: $problem. Needed by enc_wrapper's Libgcrypt backend (always built) and by bench/."
        done
        warn "Building libgpg-error $gpg_error_version and libgcrypt $gcrypt_version locally in $deps_prefix (both, so the pair stays consistent)."
        gcrypt_from=local
    fi
fi

nettle_from=system
if [[ -n ${ENC_WRAPPER_ENABLE_NETTLE:-} ]]; then
    nettle=${ENC_WRAPPER_ENABLE_NETTLE^^}
    [[ $nettle == ON || $nettle == OFF ]] || die "ENC_WRAPPER_ENABLE_NETTLE must be ON or OFF."
else
    nettle=ON
fi
if [[ $nettle == ON ]]; then
    if $force_local; then
        nettle_from=local
    elif ! sys_pc --exists nettle; then
        warn "Unavailable: nettle (found: none; required: any 3.x or 4.x with GCM-AES256 and ChaCha20-Poly1305). Needed only by enc_wrapper's Nettle backend."
        warn "Building Nettle $nettle_version locally in $deps_prefix. Set ENC_WRAPPER_ENABLE_NETTLE=OFF to skip Nettle instead."
        nettle_from=local
    fi
fi

# Every library in the local prefix shares one include and lib directory.
# Once that prefix is on the compile line, a library installed there would
# shadow the system copy's headers, so use the local copy of it as well.
if [[ $gcrypt_from == system && $nettle_from == local ]] && dep_complete libgcrypt; then
    printf 'Using local libgcrypt too: it is installed in %s alongside the local Nettle.\n' "$deps_prefix"
    gcrypt_from=local
fi
if [[ $nettle == ON && $nettle_from == system && $gcrypt_from == local ]] && dep_complete nettle; then
    printf 'Using local Nettle too: it is installed in %s alongside the local libgcrypt.\n' "$deps_prefix"
    nettle_from=local
fi

# --- Local dependency build ----------------------------------------------
download() {
    local url=$1 output=$2
    if command -v curl >/dev/null; then
        curl --fail --location --retry 2 --connect-timeout 30 --output "$output" "$url" || \
            die "Download failed: $url (curl). Check network access or place the tarball at ${output%.part} and rerun."
    elif command -v wget >/dev/null; then
        wget --tries=3 --timeout=30 --output-document="$output" "$url" || \
            die "Download failed: $url (wget). Check network access or place the tarball at ${output%.part} and rerun."
    else
        die "Neither curl nor wget is available to download $url. Install one, or place the tarball at ${output%.part} and rerun."
    fi
}

sha256_of() {
    if command -v sha256sum >/dev/null; then
        sha256sum -- "$1" | cut -d' ' -f1
    elif command -v shasum >/dev/null; then
        shasum -a 256 -- "$1" | cut -d' ' -f1
    else
        die "Neither sha256sum nor shasum is available to verify $1."
    fi
}

# build_dependency NAME PC-NAME VERSION URL SHA256 STAMP-EXTRA [CONFIGURE-ARGS...]
# Downloads to .setup/source, verifies the SHA-256 before extracting, builds
# out of tree in .setup/source/build/<release>, installs to .setup/install.
# The completion marker records version and hash; a match skips the build.
build_dependency() {
    local name=$1 pc=$2 version=$3 url=$4 sha256=$5 stamp_extra=$6
    shift 6
    local release="$name-$version" archive="$deps_source_dir/${url##*/}"
    local src="$deps_source_dir/$release" build="$deps_source_dir/build/$release"
    local log="$deps_source_dir/build/$release.log" marker="$deps_marker_dir/$pc.complete"
    local stamp="version=$version sha256=$sha256${stamp_extra:+ $stamp_extra}" actual tool extract
    if [[ -f $marker && $(<"$marker") == "$stamp" && -f $deps_prefix/lib/pkgconfig/$pc.pc ]]; then
        printf 'Reusing local %s %s in %s (marker %s).\n' "$name" "$version" "$deps_prefix" "$marker"
        return 0
    fi
    for tool in make tar; do
        command -v -- "$tool" >/dev/null || die "Required command not found for the local $name build: $tool"
    done
    if [[ $archive == *.bz2 ]]; then
        command -v bzip2 >/dev/null || die "Required command not found for the local $name build: bzip2"
    fi
    if [[ $name == nettle ]]; then
        command -v m4 >/dev/null || die "Required command not found for the local $name build: m4"
    fi
    printf '== Building local %s %s ==\n' "$name" "$version"
    mkdir -p -- "$deps_source_dir/build"
    if [[ -f $archive && $(sha256_of "$archive") != "$sha256" ]]; then
        warn "Cached $archive does not match the pinned SHA-256; downloading again."
        rm -f -- "$archive"
    fi
    if [[ ! -f $archive ]]; then
        printf 'Downloading %s\n' "$url"
        download "$url" "$archive.part"
        mv -- "$archive.part" "$archive"
    fi
    actual=$(sha256_of "$archive")
    if [[ $actual != "$sha256" ]]; then
        rm -f -- "$archive"
        die "SHA-256 mismatch for $url: expected $sha256, got $actual. Removed the download."
    fi
    printf 'SHA-256 verified: %s\n' "$archive"

    # Fresh extraction for every build, so a partial earlier one cannot leak in.
    rm -rf -- "$src" "$build"
    extract=$(mktemp -d "$deps_source_dir/.extract.XXXXXX")
    tar -xf "$archive" -C "$extract"
    [[ -x $extract/$release/configure ]] || { rm -rf -- "$extract"; die "$archive lacks $release/configure."; }
    mv -- "$extract/$release" "$src"
    rm -rf -- "$extract"

    # The RPATH lets libgcrypt find the local libgpg-error with no
    # LD_LIBRARY_PATH. --libdir pins lib/ (Nettle would pick lib64 on some
    # systems).
    local -a env_args=("LDFLAGS=-Wl,-rpath,$deps_prefix/lib${LDFLAGS:+ $LDFLAGS}")
    if [[ -n ${SETUP_DEPS_CC:-${CC:-}} ]]; then
        env_args+=("CC=${SETUP_DEPS_CC:-$CC}")
    fi
    rm -f -- "$marker"
    mkdir -p -- "$build"
    printf 'Configuring and building (log: %s)\n' "$log"
    if ! (
        cd -- "$build"
        env "${env_args[@]}" "$src/configure" --prefix="$deps_prefix" --libdir="$deps_prefix/lib" "$@"
        make -j "$jobs"
        make install
    ) > "$log" 2>&1; then
        tail -n 40 -- "$log" >&2
        die "Local $name $version build failed. Full log: $log"
    fi
    if [[ $name == nettle ]]; then
        verify_nettle_aeads
    fi
    mkdir -p -- "$deps_marker_dir"
    printf '%s\n' "$stamp" > "$marker"
    printf 'Installed local %s %s in %s\n' "$name" "$version" "$deps_prefix"
}

# The Nettle backend uses the nettle_gcm_aes256 and nettle_chacha_poly1305
# AEAD descriptors. Check that the GMP-free build still exports them.
verify_nettle_aeads() {
    local lib="$deps_prefix/lib/libnettle.so" symbol symbols
    [[ -e $lib ]] || lib="$deps_prefix/lib/libnettle.a"
    if ! command -v nm >/dev/null; then
        warn "nm not found; cannot check $lib for the AEAD descriptors. The Nettle CTests (--test) cover them."
        return 0
    fi
    # Capture first: grep -q closing the pipe early would trip pipefail.
    symbols=$(nm -D --defined-only "$lib" 2>/dev/null || nm --defined-only "$lib" 2>/dev/null || true)
    for symbol in nettle_gcm_aes256 nettle_chacha_poly1305; do
        grep -Eq " $symbol(@|\$)" <<< "$symbols" || \
            die "Local Nettle $nettle_version lacks $symbol in $lib."
    done
    printf 'Local Nettle exports nettle_gcm_aes256 and nettle_chacha_poly1305.\n'
}

if [[ $gcrypt_from == local ]]; then
    build_dependency libgpg-error gpg-error "$gpg_error_version" "$gpg_error_url" "$gpg_error_sha256" "" \
        --enable-install-gpg-error-config --disable-doc --disable-tests --disable-nls --disable-languages
    build_dependency libgcrypt libgcrypt "$gcrypt_version" "$gcrypt_url" "$gcrypt_sha256" \
        "gpg-error=$gpg_error_version/$gpg_error_sha256" \
        --with-libgpg-error-prefix="$deps_prefix" --disable-doc
    local_pc --exists 'libgcrypt >= 1.8' 'gpg-error >= 1.49' || \
        die "Local libgcrypt/gpg-error install in $deps_prefix is not visible to pkg-config."
fi
if [[ $nettle == ON && $nettle_from == local ]]; then
    # --disable-public-key drops libhogweed and the GMP dependency; the
    # symmetric AEADs live in libnettle.
    build_dependency nettle nettle "$nettle_version" "$nettle_url" "$nettle_sha256" "" \
        --disable-public-key --disable-documentation --disable-openssl
    local_pc --exists nettle || die "Local Nettle install in $deps_prefix is not visible to pkg-config."
fi

# --- env.sh for the local prefix -----------------------------------------
uses_local_deps=false
if [[ $gcrypt_from == local || ( $nettle == ON && $nettle_from == local ) ]]; then
    uses_local_deps=true
fi
if $uses_local_deps; then
    mkdir -p -- "$setup_root"
    prefix_quoted=${deps_prefix//\'/\'\\\'\'}
    cat > "$env_script" <<EOF
# Generated by scripts/setup.sh. Puts the local crypto dependency prefix
# first on PATH, LD_LIBRARY_PATH, PKG_CONFIG_PATH, and CMAKE_PREFIX_PATH.
# Source it from any directory: . '$env_script'
# Sourcing it again adds nothing; safe under set -u.
_enc_testing_prefix='$prefix_quoted'
case ":\${PATH:-}:" in
    *":\$_enc_testing_prefix/bin:"*) ;;
    *) PATH="\$_enc_testing_prefix/bin\${PATH:+:\$PATH}" ;;
esac
case ":\${LD_LIBRARY_PATH:-}:" in
    *":\$_enc_testing_prefix/lib:"*) ;;
    *) LD_LIBRARY_PATH="\$_enc_testing_prefix/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}" ;;
esac
case ":\${PKG_CONFIG_PATH:-}:" in
    *":\$_enc_testing_prefix/lib/pkgconfig:"*) ;;
    *) PKG_CONFIG_PATH="\$_enc_testing_prefix/lib/pkgconfig\${PKG_CONFIG_PATH:+:\$PKG_CONFIG_PATH}" ;;
esac
case ":\${CMAKE_PREFIX_PATH:-}:" in
    *":\$_enc_testing_prefix:"*) ;;
    *) CMAKE_PREFIX_PATH="\$_enc_testing_prefix\${CMAKE_PREFIX_PATH:+:\$CMAKE_PREFIX_PATH}" ;;
esac
export PATH LD_LIBRARY_PATH PKG_CONFIG_PATH CMAKE_PREFIX_PATH
unset _enc_testing_prefix
EOF
elif [[ -f $env_script ]]; then
    # A stale env.sh would put local libraries ahead of the system ones
    # this build links against (LD_LIBRARY_PATH outranks RUNPATH).
    printf 'No local deps used; removing stale %s.\n' "$env_script"
    rm -f -- "$env_script"
fi

# Resolve the library file in a pkg-config package's libdir (shared first).
# pc_library system|local PACKAGE NAME
pc_library() {
    local from=$1 package=$2 name=$3 libdir candidate
    libdir=$(pc_for "$from" --variable=libdir "$package")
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
    -DGCRYPT_INCLUDE_DIR="$(pc_for "$gcrypt_from" --variable=includedir libgcrypt)"
    -DGCRYPT_LIBRARY="$(pc_library "$gcrypt_from" libgcrypt gcrypt)"
    -DGPG_ERROR_INCLUDE_DIR="$(pc_for "$gcrypt_from" --variable=includedir gpg-error)"
    -DGPG_ERROR_LIBRARY="$(pc_library "$gcrypt_from" gpg-error gpg-error)"
)
if [[ $nettle == ON ]]; then
    crypto_args+=(
        -DNETTLE_INCLUDE_DIR="$(pc_for "$nettle_from" --variable=includedir nettle)"
        -DNETTLE_LIBRARY="$(pc_library "$nettle_from" nettle nettle)"
    )
fi
# CMAKE_INSTALL_RPATH_USE_LINK_PATH gives the installed libenc_wrapper.so a
# RUNPATH to every non-system library directory it links, i.e. the local
# prefix when it is used. bench/ sets the same option in its CMakeLists.txt.
cmake_args=(
    -DCMAKE_BUILD_TYPE=Release
    -DCMAKE_INSTALL_PREFIX="$install_dir"
    -DCMAKE_EXPORT_COMPILE_COMMANDS=ON
    -DCMAKE_INSTALL_RPATH_USE_LINK_PATH=ON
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
nettle_info=disabled
if [[ $nettle == ON ]]; then
    nettle_info="$(pc_for "$nettle_from" --modversion nettle) ($(pc_for "$nettle_from" --variable=prefix nettle)) [$nettle_from]"
fi
compiler=$(sed -n 's/^CMAKE_C_COMPILER:[A-Z]*=//p' "$build_dir/CMakeCache.txt")
{
    printf 'profile=%s\n' "$profile"
    printf 'date=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'enc_wrapper_revision=%s\n' "$revision"
    printf 'enc_wrapper_worktree=%s\n' "$revision_state"
    printf 'enc_wrapper_source=%s\n' "$source_dir"
    printf 'libgcrypt=%s (%s) [%s]\n' "$(pc_for "$gcrypt_from" --modversion libgcrypt)" \
        "$(pc_for "$gcrypt_from" --variable=prefix libgcrypt)" "$gcrypt_from"
    printf 'gpg-error=%s (%s) [%s]\n' "$(pc_for "$gcrypt_from" --modversion gpg-error)" \
        "$(pc_for "$gcrypt_from" --variable=prefix gpg-error)" "$gcrypt_from"
    printf 'nettle=%s\n' "$nettle_info"
    if $uses_local_deps; then
        printf 'local_deps_prefix=%s\n' "$deps_prefix"
        printf 'local_deps_env=%s\n' "$env_script"
    else
        printf 'local_deps_prefix=none\n'
    fi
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
    # Capture first: piping into grep -q can SIGPIPE ctest, and pipefail
    # would then report a revision that has tests as having none.
    if ! ctest_list=$(ctest --test-dir "$build_dir" -N 2>&1); then
        printf '%s\n' "$ctest_list" >&2
        die "'ctest --test-dir $build_dir -N' failed (output above). Build and install succeeded; see $info_file."
    fi
    if ! grep -q 'Test *#' <<< "$ctest_list"; then
        die "enc_wrapper $revision registers no CTests (wrapper/CMakeLists.txt has no include(CTest)/add_test). Build and install succeeded; see $info_file."
    fi
    ctest --test-dir "$build_dir" --output-on-failure --no-tests=error
fi

printf '\n== enc_wrapper + bench setup complete (%s) ==\n' "$profile"
cat "$info_file"
printf 'build_info=%s\n' "$info_file"
if $uses_local_deps; then
    printf '\nLocal crypto deps are in %s. The built binaries find them via RPATH.\n' "$deps_prefix"
    printf 'For other tools (pkg-config, cmake, gpgrt-config), run:\n  source %q\n' "$env_script"
fi
