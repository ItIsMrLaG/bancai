FROM ubuntu:24.04 AS build
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl git xz-utils \
    && rm -rf /var/lib/apt/lists/*

# Zig 0.17.0, checksums from https://ziglang.org/download/index.json
RUN set -eu; arch=$(uname -m); \
    case "$arch" in \
        x86_64) sha=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026 ;; \
        aarch64) sha=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8 ;; \
        *) echo "Unsupported architecture: $arch"; exit 1 ;; \
    esac; \
    curl -fsSL --retry 4 "https://ziglang.org/download/0.17.0/zig-$arch-linux-0.17.0.tar.xz" -o zig.tar.xz; \
    echo "$sha  zig.tar.xz" | sha256sum -c -; \
    mkdir /opt/zig; \
    tar --no-same-owner -xJf zig.tar.xz -C /opt/zig --strip-components=1; \
    rm zig.tar.xz

WORKDIR /src
RUN git clone https://github.com/danil-zaripov/QTreeBancai.git QTreeBancai \
    && git -C QTreeBancai checkout a654dc3df0601a094fc22ac0be5b1ceb5583f66d

WORKDIR /src/bancai
COPY build.zig build.zig.zon ./
COPY vendor/ vendor/
COPY tools/ tools/
COPY src/ src/
RUN set -eu; mkdir /opt/bin; \
    for block in 32 64; do \
        /opt/zig/zig build -Doptimize=ReleaseFast -Dtime-eval=true \
            -Dfetcher=work_stealing -Dmulti_heap=work_stealing -Dblock_size="$block"; \
        cp zig-out/bin/bancai "/opt/bin/bancai-$block"; \
    done

FROM ubuntu:24.04 AS runtime
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    fonts-dejavu-core python3-matplotlib && rm -rf /var/lib/apt/lists/*

COPY --from=build /opt/bin/ /opt/bin/
COPY --from=build /src/QTreeBancai/src/ /opt/QTreeBancai/src/
COPY --from=build /src/QTreeBancai/experiments_bfs/ /opt/QTreeBancai/experiments_bfs/
COPY --from=build /src/QTreeBancai/test/bfs_tests.in /opt/QTreeBancai/test/bfs_tests.in

WORKDIR /bench
ENV DEPS=/opt BANCAI_BIN_DIR=/opt/bin RESULTS_DIR=/results MPLCONFIGDIR=/tmp/matplotlib
COPY bench-qtree.sh qtree_results.py ./
ENTRYPOINT ["./bench-qtree.sh"]

# Optional comparison image. BuildKit skips these stages for the default target.
FROM ubuntu:24.04 AS inpla-build
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    bison build-essential ca-certificates flex git patch && rm -rf /var/lib/apt/lists/*
WORKDIR /src
RUN git clone https://github.com/Lamagraph/QTreeInpla.git QTreeInpla \
    && git -C QTreeInpla checkout 14cc5cad4484e99c5e3cea392763401895124ae6
RUN git clone -b experiments https://github.com/Lamagraph/inpla.git inpla \
    && git -C inpla checkout 3cf3efd623ad76cdf2b3da3684ad574a148163bd
COPY inpla-timing.patch ./
RUN git -C inpla apply /src/inpla-timing.patch && make -C inpla thread

FROM runtime AS compare
ENV WITH_INPLA=1
COPY --from=inpla-build /src/inpla/inpla /opt/inpla/inpla
COPY --from=inpla-build /src/QTreeInpla/src/ /opt/QTreeInpla/src/
COPY --from=inpla-build /src/QTreeInpla/experiments_bfs/ /opt/QTreeInpla/experiments_bfs/
COPY --from=inpla-build /src/QTreeInpla/test/bfs_tests.in /opt/QTreeInpla/test/bfs_tests.in

FROM runtime AS bancai
