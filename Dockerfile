# syntax=docker/dockerfile:1
# -----------------------------------------------------------------------------
# DV toolchain image for tilelink-to-axi4-bridge (Chisel 7 -> SystemVerilog, then Verilator / Icarus / cocotb /
# SymbiYosys).  Added 2026-10-31 for the shared dv-swarm-kit; mirrors .github/workflows/ci.yml:
#   JDK 17 + sbt (elab)   apt verilator + iverilog + lcov (sim, coverage)   cocotb 1.9.2 + pyuvm 4.0.1 (cocotb)
#   yosys from the OSS CAD Suite build CI pins (formal uses the built-in `read -sv`) + SymbiYosys + yices
#   (`smtbmc yices`).  apt's Yosys 0.33 cannot parse the packed 2-D arrays Chisel 7 emits ("syntax error,
#   unexpected '['" on the first Railway run, 2026-12-21), so only Yosys comes from the suite; the other tools stay apt.
# The first `make elab` downloads Chisel/firtool via sbt (network needed once per container).
#
# Stages: tools = toolchain only (CI-style, devcontainer target); full (last) = tools + this repo + the
# dv-swarm-kit entrypoint (Railway batch, swarm workflow).  `docker run <img>` runs `make check`.
# Built + smoke-tested by .github/workflows/tools-image.yml (first built 2026-12-19); from main it publishes the
# `tools` stage as ghcr.io/markrthomas/tilelink-to-axi4-bridge/dv-tools:tools-main for docker/Dockerfile.railway.
# -----------------------------------------------------------------------------
# -----------------------------------------------------------------------------
# uvm-builder: a UVM-capable Verilator, from source.  apt's Verilator (5.020) can't
# compile Accellera uvm-core, so the SV-UVM tier (verification/uvm/, make uvm-sv*,
# the uvm-sv-rr random sweep) gets its own 5.050 under /opt/verilator-uvm.  It is
# NOT put first on PATH: the other flows keep apt verilator, as CI does (formal/chi
# pin 5.047 because 5.049+ ICEs on TLCToCHI.sv under --coverage).  The SV-UVM
# Makefile picks it up via UVM_VERILATOR.  No ccache here, so the installed
# verilated.mk doesn't hard-wire a ccache the runtime image might not have.
# -----------------------------------------------------------------------------
FROM ubuntu:24.04 AS uvm-builder
ARG VERILATOR_UVM_REF=v5.050
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates git make g++ autoconf flex bison libfl-dev help2man perl python3 zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 -b "${VERILATOR_UVM_REF}" https://github.com/verilator/verilator /src/verilator \
    && cd /src/verilator && autoconf && ./configure --prefix=/opt/verilator-uvm \
    && make -j"$(nproc)" && make install && rm -rf /src/verilator

FROM ubuntu:24.04 AS tools

ARG SBT_VERSION=1.10.5
ARG YICES_VERSION=2.6.5
ARG SBY_REF=79fc9eddca5e33a28cc2f2cd19c9825efd9a7255   # SymbiYosys main as of 2026-11-10, pinned
ARG COCOTB_VERSION=1.9.2
# OSS CAD Suite build for Yosys: must equal the setup-oss-cad-suite `version:` pin in .github/workflows/ci.yml
# (tools-image.yml checks it)
ARG OSS_CAD_SUITE_DATE=2026-04-13
ARG PYUVM_VERSION=4.0.1

ENV DEBIAN_FRONTEND=noninteractive
# bare C locale in containers makes Python's stdout ASCII-only; non-ASCII banners would then crash a run
ENV LANG=C.UTF-8 LC_ALL=C.UTF-8 PYTHONIOENCODING=UTF-8 PYTHONUTF8=1 PYTHONUNBUFFERED=1

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl git make g++ xz-utils \
        openjdk-17-jdk-headless \
        verilator iverilog lcov \
        python3 python3-dev python3-venv \
    && rm -rf /var/lib/apt/lists/*

# sbt (launcher; the project pins sbt.version in project/build.properties)
RUN curl -fsSL "https://github.com/sbt/sbt/releases/download/v${SBT_VERSION}/sbt-${SBT_VERSION}.tgz" | tar -xz -C /opt \
    && ln -s /opt/sbt/bin/sbt /usr/local/bin/sbt

# yices2 (prebuilt static) for the `smtbmc yices` formal engine
RUN curl -fsSL "https://github.com/SRI-CSL/yices2/releases/download/Yices-${YICES_VERSION}/yices-${YICES_VERSION}-x86_64-pc-linux-gnu-static-gmp.tar.gz" \
      | tar -xz -C /opt \
    && ln -s /opt/yices-${YICES_VERSION}/bin/* /usr/local/bin/

# Python: cocotb (CI pin) + SymbiYosys's runtime deps, in a venv (PEP 668)
ENV VIRTUAL_ENV=/opt/venv
RUN python3 -m venv "$VIRTUAL_ENV"
ENV PATH="$VIRTUAL_ENV/bin:$PATH"
RUN pip install --no-cache-dir --upgrade pip \
    && pip install --no-cache-dir "cocotb==${COCOTB_VERSION}" "pyuvm==${PYUVM_VERSION}" click

# Yosys from the OSS CAD Suite (only Yosys: exec wrappers on PATH - its launchers find their libs relative to their
# own path, so symlinks don't work - and the suite's bin/ stays off PATH, so verilator/iverilog/python stay as above).
RUN d="${OSS_CAD_SUITE_DATE}" \
    && curl -fsSL "https://github.com/YosysHQ/oss-cad-suite-build/releases/download/${d}/oss-cad-suite-linux-x64-$(echo "$d" | tr -d -).tgz" \
         | tar -xz -C /opt \
    && for t in yosys yosys-abc yosys-config yosys-filterlib yosys-smtbmc yosys-witness; do \
         printf '#!/bin/sh\nexec /opt/oss-cad-suite/bin/%s "$@"\n' "$t" > "/usr/local/bin/$t" && chmod +x "/usr/local/bin/$t"; \
       done

# SymbiYosys (pure Python)
RUN git clone https://github.com/YosysHQ/sby /tmp/sby && git -C /tmp/sby checkout "${SBY_REF}" \
    && make -C /tmp/sby install PREFIX=/opt/sby && rm -rf /tmp/sby
ENV PATH="/opt/sby/bin:$PATH"

# Claude Code CLI + gh for swarm runs (dv-swarm-kit: devcontainer, swarm workflow, Railway swarm service).
ARG WITH_CLAUDE=0
ARG CLAUDE_CODE_VERSION=2.1.322   # pinned: bump on purpose, in a PR
ARG NODE_MAJOR=22                 # Node.js from NodeSource; Claude Code needs >= 22 (Ubuntu ships 18)
RUN if [ "$WITH_CLAUDE" = "1" ]; then \
      apt-get update && apt-get install -y --no-install-recommends ca-certificates curl gnupg gh \
      && install -d -m 0755 /etc/apt/keyrings \
      && curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
      && echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" \
           > /etc/apt/sources.list.d/nodesource.list \
      && apt-get update && apt-get install -y --no-install-recommends nodejs \
      && npm install -g @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION} \
      && claude --version && rm -rf /var/lib/apt/lists/*; \
    fi

# SV-UVM toolchain: Verilator 5.050 (above) + Accellera uvm-core at the commit
# verification/uvm/Makefile pins (UVM_REF - keep the two in step; the Makefile
# honours UVM_HOME / UVM_VERILATOR, so no per-run clone or compile of either).
ARG UVM_REF=78c06547a2a0a29b3dc9dcafae62b75b2ff61544
COPY --from=uvm-builder /opt/verilator-uvm /opt/verilator-uvm
RUN git clone -q https://github.com/accellera-official/uvm-core /opt/uvm-core \
    && git -C /opt/uvm-core checkout -q "${UVM_REF}" && rm -rf /opt/uvm-core/.git
ENV UVM_HOME=/opt/uvm-core/src UVM_VERILATOR=/opt/verilator-uvm/bin/verilator

RUN java -version 2>&1 | head -1 && sbt --script-version && verilator --version && "$UVM_VERILATOR" --version && test -f "$UVM_HOME/uvm_pkg.sv" && iverilog -V | head -1 \
    && yosys -V && sby --help >/dev/null && yices --version | head -1 \
    && python -c "import cocotb; print('cocotb', cocotb.__version__)" \
    && python -c "import pyuvm; print('pyuvm', pyuvm.__version__)"

# -----------------------------------------------------------------------------
# full: the toolchain + this repo (Railway / swarm workflow).
# -----------------------------------------------------------------------------
FROM tools AS full
WORKDIR /work
COPY . /work
RUN chmod +x docker/*.sh
# dv-swarm-kit entrypoint: no args = the Railway batch; any other command (e.g. the CMD below) is exec'd
ENTRYPOINT ["/work/docker/entrypoint.sh"]
CMD ["make", "check"]
