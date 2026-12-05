# Build image for Scryer ffmpeg's standalone Linux binary: glibc 2.28
# (manylinux_2_28, AlmaLinux 8).
#
# The compiler, linker and archiver are not in the image. toolchain.sh builds
# them from the pinned sources (GCC, LLVM and mold; sources.txt) into a
# folder of their own, run in this image with that folder mounted at
# /opt/scryer-toolchain; deps.sh and build.sh then run here with the same
# folder mounted, and find clang, ld.mold and llvm-ar first on PATH. Built on
# this base, the toolchain and everything it builds need glibc 2.28 only.
#
# gcc-toolset-14 is the compiler that builds GCC; nothing else uses it.
FROM quay.io/pypa/manylinux_2_28_x86_64@sha256:d325f4e0a9735c2dd2f37e20ebd5e3c062ad21de0f33cdb8b932d094662f0c05
# nasm (AppStream) and ninja (PowerTools) for the libraries; flex, GMP, MPFR
# and MPC for building GCC from its repository. AlmaLinux 8 only; EPEL and
# every other configured repository stay off.
RUN dnf -y --disablerepo='*' --enablerepo=baseos,appstream,powertools install \
        nasm ninja-build flex gmp-devel mpfr-devel libmpc-devel \
 && dnf clean all
# meson 1.12 needs Python 3.10 or newer: the image's CPython 3.14 comes
# first as python3.
ENV PATH=/opt/scryer-toolchain/bin:/opt/python/cp314-cp314/bin:/opt/rh/gcc-toolset-14/root/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
