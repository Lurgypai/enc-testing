cmake_minimum_required(VERSION 3.20)
project(enc_bench LANGUAGES C)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS ON) # gethostname, getopt_long

# Revisions baked into the results-file header. scripts/setup.sh sets these.
set(ENC_BENCH_REVISION "unknown" CACHE STRING "enc-testing (bench) source revision")
set(ENC_WRAPPER_REVISION "unknown" CACHE STRING "enc_wrapper revision linked against")

find_package(MPI REQUIRED COMPONENTS C)
# Installed by enc_wrapper into <prefix>/cmake; pass -DCMAKE_PREFIX_PATH=<prefix>.
find_package(enc_wrapper CONFIG REQUIRED)

# Link-time rpath to the enc_wrapper install so installed binaries run
# without LD_LIBRARY_PATH.
set(CMAKE_INSTALL_RPATH_USE_LINK_PATH ON)
set(CMAKE_INSTALL_RPATH "\$ORIGIN/../lib")

add_library(bench_common STATIC src/bench_common.c)
target_include_directories(bench_common PUBLIC src)
target_link_libraries(bench_common PUBLIC MPI::MPI_C enc_wrapper::enc_wrapper)
target_compile_options(bench_common PUBLIC -Wall -Wextra)

foreach(exe enc_bench enc_verify)
    add_executable(${exe} src/${exe}.c)
    target_link_libraries(${exe} PRIVATE bench_common)
    target_compile_definitions(${exe} PRIVATE
        ENC_BENCH_REVISION="${ENC_BENCH_REVISION}"
        ENC_WRAPPER_REVISION="${ENC_WRAPPER_REVISION}")
endforeach()

install(TARGETS enc_bench enc_verify RUNTIME DESTINATION bin)
