FROM debian:trixie-slim

# Hardened image for AI work on untrusted code.
# The agent reads the untrusted repo from /code (mounted read-only at run
# time) and writes its output to /work (mounted read-write). It may
# EXECUTE build/test commands — anything in /work is treated as untrusted
# too. Containment is provided at run time by run.sh: gVisor (runsc)
# runtime, rootless podman, cap-drop, resource limits, internal network
# with proxy-only egress, ephemeral filesystem.
# No API keys are baked in; pass MISTRAL_API_KEY at run time (use a
# separate, spending-capped key).

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      git \
      uv \
      build-essential \
      python3 \
      python3-pip \
      python3-venv \
      nodejs \
      npm \
      golang-go \
      rustc \
      cargo \
 && rm -rf /var/lib/apt/lists/*
# The toolchain set above is editable — trim or extend it for the
# codebase being analyzed. Note: package installation at RUN time needs
# network (available at image build); at container run time the network
# is proxy-only, so the agent cannot apt/pip/npm-install new packages
# unless you deliberately allowlist those registries in squid.conf.

# Install Mistral Vibe as a uv-managed tool (system-wide, readable by all).
# Pin the version for reproducibility if desired: mistral-vibe==<version>
ENV UV_TOOL_DIR=/opt/uv-tools \
    UV_TOOL_BIN_DIR=/usr/local/bin \
    UV_PYTHON_INSTALL_DIR=/opt/uv-python
RUN uv tool install --python 3.14 mistral-vibe \
 && chmod -R a+rX /opt/uv-tools /opt/uv-python

# Unprivileged user inside the container; the agent runs as this user.
RUN useradd --create-home --shell /bin/bash analyst

# Analysis dir (the agent's cwd) with the hardened configuration.
# This dir is ours and is trusted at run time (--trust); /code and /work
# are added via --add-dir and are NEVER trusted, so any .vibe/ config or
# hooks shipped inside the untrusted repo are never loaded.
COPY vibe-config.toml /home/analyst/analysis/.vibe/config.toml
COPY verify-inner.sh /home/analyst/verify-inner.sh
RUN chown -R analyst:analyst /home/analyst \
 && chmod +x /home/analyst/verify-inner.sh

USER analyst
WORKDIR /home/analyst/analysis

# Default command: the agent. run.sh overrides/extends this with
# --trust --add-dir /code --add-dir /work and the proxy environment.
CMD ["vibe"]
