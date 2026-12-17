# zimg as a static library, built by CMake (deps.sh build_zimg).
#
# zimg's own build is autotools, which none of the build machines otherwise
# need. This builds the same library from the same sources: the files
# Makefile.am lists for libzimg, its per-file SIMD options, and zimg.pc.
# ZIMG_SOURCE is the fetched source tree.
#
# Makefile.am compiles each instruction set's files with that set enabled
# and nothing else; the library picks them at run time by CPU check, so the
# rest of it stays free of those instructions. The files carry the set in
# their names, and the options here follow the names. AVX-512 is built
# whenever the compiler takes the options, as zimg's configure does.

cmake_minimum_required(VERSION 3.16)
project(zimg LANGUAGES CXX)

if(NOT ZIMG_SOURCE)
    message(FATAL_ERROR "pass -DZIMG_SOURCE=<zimg source tree>")
endif()
# The version zimg's configure.ac declares, for zimg.pc.
file(STRINGS "${ZIMG_SOURCE}/configure.ac" init REGEX "^AC_INIT")
string(REGEX REPLACE "^AC_INIT\\(\\[zimg\\], \\[([0-9.]+)\\].*" "\\1" version "${init}")
set(src "${ZIMG_SOURCE}/src/zimg")

set(CMAKE_CXX_STANDARD 14)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(dirs api colorspace common depth graph resize unresize)
set(sources)
foreach(d IN LISTS dirs)
    file(GLOB s CONFIGURE_DEPENDS "${src}/${d}/*.cpp")
    list(APPEND sources ${s})
endforeach()

set(defs NDEBUG)
string(TOLOWER "${CMAKE_SYSTEM_PROCESSOR}" cpu)
if(cpu MATCHES "^(x86_64|amd64)$")
    list(APPEND defs ZIMG_X86 ZIMG_X86_AVX512)
    foreach(d IN LISTS dirs)
        file(GLOB s CONFIGURE_DEPENDS "${src}/${d}/x86/*.cpp")
        list(APPEND sources ${s})
    endforeach()
    set(avx512 -mavx512f -mavx512cd -mavx512vl -mavx512bw -mavx512dq)
    foreach(f IN LISTS sources)
        get_filename_component(n "${f}" NAME_WE)
        if(n MATCHES "_avx512_vnni$")
            set(o ${avx512} -mavx512vnni)
        elseif(n MATCHES "_avx512$")
            set(o ${avx512})
        elseif(n MATCHES "_avx2$")
            set(o -mavx2 -mf16c -mfma)
        elseif(n MATCHES "_ivb$")
            set(o -mavx -mf16c)
        elseif(n MATCHES "_avx$")
            set(o -mavx)
        elseif(n MATCHES "_sse2$")
            set(o -msse2)
        elseif(n MATCHES "_sse$")
            set(o -msse)
        else()
            continue()
        endif()
        set_source_files_properties("${f}" PROPERTIES COMPILE_OPTIONS "${o}")
    endforeach()
elseif(cpu MATCHES "^(arm64|aarch64)$")
    # NEON is part of the AArch64 base: no options.
    list(APPEND defs ZIMG_ARM)
    foreach(d IN LISTS dirs)
        file(GLOB s CONFIGURE_DEPENDS "${src}/${d}/arm/*.cpp")
        list(APPEND sources ${s})
    endforeach()
else()
    message(FATAL_ERROR "zimg: no SIMD set for ${CMAKE_SYSTEM_PROCESSOR}")
endif()

add_library(zimg STATIC ${sources})
target_include_directories(zimg PRIVATE "${src}")
target_compile_definitions(zimg PRIVATE ${defs})

install(TARGETS zimg ARCHIVE DESTINATION lib)
install(FILES "${src}/api/zimg.h" "${src}/api/zimg++.hpp" DESTINATION include)

# zimg.pc as zimg's configure writes it. A static link needs the C++
# runtime: libc++ on macOS, libstdc++ on Linux (deps.sh makes that static);
# with the MSVC ABI the static C runtime brings it.
if(APPLE)
    set(stl "-lc++")
elseif(MSVC)
    set(stl "")
else()
    set(stl "-lstdc++ -lm")
endif()
file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/zimg.pc" CONTENT "prefix=${CMAKE_INSTALL_PREFIX}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: zimg
Description: Scaling, colorspace conversion, and dithering library
Version: ${version}

Libs: -L\${libdir} -lzimg
Libs.private: ${stl}
Cflags: -I\${includedir}
" @ONLY)
install(FILES "${CMAKE_BINARY_DIR}/zimg.pc" DESTINATION lib/pkgconfig)
