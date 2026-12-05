# Build toolchain for Scryer ffmpeg's standalone Linux binary: glibc 2.28
# (manylinux_2_28, AlmaLinux 8) with GCC 14 from gcc-toolset-14.
FROM quay.io/pypa/manylinux_2_28_x86_64@sha256:d325f4e0a9735c2dd2f37e20ebd5e3c062ad21de0f33cdb8b932d094662f0c05
# nasm (AppStream) and ninja (PowerTools) from AlmaLinux 8 only; EPEL and
# every other configured repository stay off.
RUN dnf -y --disablerepo='*' --enablerepo=baseos,appstream,powertools install nasm ninja-build \
 && dnf clean all
# meson 1.12 needs Python 3.10 or newer: the image's CPython 3.14 comes
# first as python3.
ENV PATH=/opt/python/cp314-cp314/bin:/opt/rh/gcc-toolset-14/root/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
