# Included into SVT-AV1's top-level project when the compiler is clang-cl
# (deps.sh passes it as CMAKE_PROJECT_INCLUDE on Windows).
#
# SVT-AV1 gives variance_window_avx512icl.c its -mavx512vnni only when the
# compiler is not MSVC. CMake counts clang-cl as MSVC, and clang-cl, unlike
# cl, refuses an intrinsic whose target feature is not enabled. The option
# goes on that one file, as SVT-AV1 does for other compilers: the function
# is reached only through the run-time CPU check, so the rest of the library
# must stay free of VNNI instructions.
#
# The call is deferred to the end of the top-level directory, when the
# subdirectory that owns the file exists.
function(scryer_svtav1_vnni)
    set(dir "${CMAKE_SOURCE_DIR}/Source/Lib/ASM_AVX512")
    if(EXISTS "${dir}/variance_window_avx512icl.c" AND CMAKE_C_COMPILER_ID MATCHES "Clang")
        set_source_files_properties("${dir}/variance_window_avx512icl.c"
            DIRECTORY "${dir}"
            PROPERTIES COMPILE_OPTIONS "-mavx512vnni")
    endif()
endfunction()
cmake_language(DEFER DIRECTORY "${CMAKE_SOURCE_DIR}" CALL scryer_svtav1_vnni)
