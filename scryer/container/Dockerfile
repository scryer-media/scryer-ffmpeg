# The transcode worker's ffmpeg and GPU user space, as a distroless image.
#
# Build (from the folder holding this file's checkout):
#
#   docker build \
#     --build-context ffsrc=<ffmpeg tree, with fetch.sh's sources in .build/deps/src> \
#     --build-context recipe=<this checkout's scryer/ folder> \
#     --build-context linuxtc=<the prefix scryer/linux/toolchain.sh built> \
#     -f scryer/container/Dockerfile -t scryer-ffmpeg:local scryer/container
#
# The ffmpeg tree is read-only here; recipe's scripts replace its scryer/.
# The build stage builds every library from the pinned sources in
# scryer/sources.txt (fetch.sh --platform container plus the linux set).
# ffmpeg and the static libraries linked into it are built with the Linux
# toolchain (clang, mold, ThinLTO; build.conf), mounted read-only at
# /opt/scryer-toolchain; it was built against glibc 2.28 and runs here. Its
# context is not named toolchain: a context named after a stage replaces
# that stage. The
# shared GPU user space the image ships is built with Debian 13's compiler
# (deps.sh), so its C++ libraries need only the libstdc++ the distroless
# base already carries. The final image is distroless: ffmpeg, the shared
# libraries it and the GPU drivers need, Intel's iHD VA driver and Quick Sync
# runtime, Mesa's VA drivers (AMD radeonsi, and d3d12 for WSL2: two names for
# one libgallium) and RADV, and the Vulkan loader. No shell, package manager,
# headers, static archives or tools.
#
# GPUs arrive at run time from the container engine: /dev/dri/renderD* for
# Intel and AMD; NVIDIA's driver libraries through NVIDIA's container
# toolkit (legacy hook or CDI). Runs as any non-root user; access to a
# render node comes from a supplementary group (the host's render group).
#
# WSL2 reaches the GPU through Direct3D 12. The engine passes
# --device /dev/dxg, the vgem DRM nodes WSL2 provides under /dev/dri (libva
# opens one, and Mesa goes from it to d3d12), and
# -v /usr/lib/wsl:/usr/lib/wsl:ro, and sets LIBVA_DRIVER_NAME=d3d12 (libva
# cannot tell d3d12 from the vgem node). libd3d12.so, libd3d12core.so and
# libdxcore.so are the host's, from /usr/lib/wsl/lib, never the image's;
# Mesa's RUNPATH includes that folder. LIBVA_DRIVER_NAME is not set in the
# image: Intel and AMD hosts take their driver from the render node.

ARG DEBIAN=debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2
ARG DISTROLESS=gcr.io/distroless/cc-debian13:nonroot@sha256:29ee70762214fe8190cea04ef1c0a84a8365879e047ce8f911ae5a5ab2355fa2

FROM ${DISTROLESS} AS base

FROM ${DEBIAN} AS toolchain
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential cmake ninja-build nasm pkgconf python3 \
        python3-mako python3-yaml python3-packaging bison flex glslang-tools \
        libelf-dev binutils busybox-static \
    && rm -rf /var/lib/apt/lists/*

FROM toolchain AS build
# Parallel build jobs; pass --build-arg JOBS=N to suit the build machine.
ARG JOBS=12
ENV PREFIX=/opt/scryer
ENV PATH=/opt/scryer-toolchain/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
# Codec libraries (static, linked into ffmpeg), then the shared GPU stack.
# Each step is its own layer so a failure resumes there. The steps that
# build with the Linux toolchain mount it; the GPU stack's steps use
# Debian's compiler only.
RUN --network=none --mount=type=bind,from=ffsrc,target=/ffsrc --mount=type=bind,from=recipe,target=/ffsrc/scryer \
    --mount=type=bind,from=linuxtc,target=/opt/scryer-toolchain \
    nice -n 19 sh /ffsrc/scryer/deps.sh --container --src-dir /ffsrc/.build/deps/src \
        --prefix "$PREFIX" --build-root /build/deps --jobs "$JOBS" \
        zlib nvcodec vulkan_headers svtav1 aom x265 x264 opus dav1d zimg leptonica tesseract
RUN --network=none --mount=type=bind,from=ffsrc,target=/ffsrc --mount=type=bind,from=recipe,target=/ffsrc/scryer \
    --mount=type=bind,from=linuxtc,target=/opt/scryer-toolchain \
    nice -n 19 sh /ffsrc/scryer/deps.sh --container --src-dir /ffsrc/.build/deps/src \
        --prefix "$PREFIX" --build-root /build/deps --jobs "$JOBS" \
        libdrm_shared libva libvpl
RUN --network=none --mount=type=bind,from=ffsrc,target=/ffsrc --mount=type=bind,from=recipe,target=/ffsrc/scryer \
    nice -n 19 sh /ffsrc/scryer/deps.sh --container --src-dir /ffsrc/.build/deps/src \
        --prefix "$PREFIX" --build-root /build/deps --jobs "$JOBS" \
        gmmlib media_driver
RUN --network=none --mount=type=bind,from=ffsrc,target=/ffsrc --mount=type=bind,from=recipe,target=/ffsrc/scryer \
    nice -n 19 sh /ffsrc/scryer/deps.sh --container --src-dir /ffsrc/.build/deps/src \
        --prefix "$PREFIX" --build-root /build/deps --jobs "$JOBS" \
        vpl_gpu_rt
RUN --network=none --mount=type=bind,from=ffsrc,target=/ffsrc --mount=type=bind,from=recipe,target=/ffsrc/scryer \
    nice -n 19 sh /ffsrc/scryer/deps.sh --container --src-dir /ffsrc/.build/deps/src \
        --prefix "$PREFIX" --build-root /build/deps --jobs "$JOBS" \
        directx_headers
RUN --network=none --mount=type=bind,from=ffsrc,target=/ffsrc --mount=type=bind,from=recipe,target=/ffsrc/scryer \
    nice -n 19 sh /ffsrc/scryer/deps.sh --container --src-dir /ffsrc/.build/deps/src \
        --prefix "$PREFIX" --build-root /build/deps --jobs "$JOBS" \
        mesa
RUN --network=none --mount=type=bind,from=ffsrc,target=/ffsrc --mount=type=bind,from=recipe,target=/ffsrc/scryer \
    nice -n 19 sh /ffsrc/scryer/deps.sh --container --src-dir /ffsrc/.build/deps/src \
        --prefix "$PREFIX" --build-root /build/deps --jobs "$JOBS" \
        vulkan_loader
RUN --network=none --mount=type=bind,from=ffsrc,target=/ffsrc --mount=type=bind,from=recipe,target=/ffsrc/scryer \
    --mount=type=bind,from=linuxtc,target=/opt/scryer-toolchain \
    nice -n 19 sh /ffsrc/scryer/build.sh --platform linux --build-dir /build/ffmpeg \
        --deps-prefix "$PREFIX" --rpath "$PREFIX/lib" --jobs "$JOBS"

COPY --from=base /usr/lib/x86_64-linux-gnu /base-libdir
RUN --network=none --mount=type=bind,from=recipe,target=/recipe \
    mkdir /stage && sh /recipe/container/stage.sh "$PREFIX" /build/ffmpeg/ffmpeg /base-libdir /stage

FROM base AS image
COPY --from=build /stage/ /
# NVIDIA's toolkit injects the driver libraries NVENC, NVDEC and CUDA need
# when these capabilities are requested; nothing NVIDIA is in the image.
ENV NVIDIA_DRIVER_CAPABILITIES=compute,video
USER 65532:65532
WORKDIR /tmp
ENTRYPOINT ["/opt/scryer/bin/ffmpeg"]
