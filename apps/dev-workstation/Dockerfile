# One simulated developer: Claude Code (installed at container start, never baked in), the
# Agent Observability CLI and Claude Code plugin, the stdio MCP servers the demo prompts use, the
# sign-in bot (tmux + headless Chromium) and the unattended traffic loop.
#
# Build context is the REPOSITORY ROOT (it needs apps/mcp-tools, apps/gateway/claude-install.sh,
# agent-host/prompts and agent-host/codebase): docker build -f apps/dev-workstation/Dockerfile .
# Base images are pinned by tag and multi-arch index digest; bump both together.
# Dockerfile.dockerignore next to this file limits what the context sends.

FROM ghcr.io/astral-sh/uv:0.13.13@sha256:b22461f453ec935bce4a4c3f81f6a0b108868936a28d19ba268187a561bb27af AS uv

FROM --platform=$BUILDPLATFORM ghcr.io/sigstore/cosign/cosign:v3.1.6@sha256:7d08ec40d6f6fd9ced81a498c367ee6d4dd90d73218f58a791f78661bdbef769 AS cosign

FROM --platform=$BUILDPLATFORM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e AS codex
ARG CODEX_VERSION=0.162.1
ARG TARGETARCH
COPY --from=cosign /ko-app/cosign /usr/local/bin/cosign
# hadolint ignore=DL3008
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    case "$TARGETARCH" in arm64) arch=aarch64 ;; amd64) arch=x86_64 ;; *) exit 1 ;; esac; \
    package="codex-package-${arch}-unknown-linux-musl.tar.gz"; \
    base="https://github.com/openai/codex/releases/download/rust-v${CODEX_VERSION}"; \
    curl -fsSL --retry 3 "$base/$package" -o "$package"; \
    curl -fsSL --retry 3 "$base/$package.sigstore" -o "$package.sigstore"; \
    curl -fsSL --retry 3 "$base/codex-package_SHA256SUMS" -o checksums; \
    awk -v name="$package" '$2 == name || $2 == "*" name' checksums > selected.sha256; \
    test -s selected.sha256; sha256sum -c selected.sha256; \
    cosign verify-blob --bundle "$package.sigstore" \
      --certificate-identity "https://github.com/openai/codex/.github/workflows/rust-release.yml@refs/tags/rust-v${CODEX_VERSION}" \
      --certificate-oidc-issuer https://token.actions.githubusercontent.com "$package"; \
    mkdir -p /opt/codex; tar -xzf "$package" -C /opt/codex

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e AS release-key
ARG RELEASE_SIGNER_URL=https://downloads.claude.ai/keys/claude-code.asc
ARG RELEASE_SIGNER_FPR=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# hadolint ignore=DL3008
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl gnupg \
    && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    curl -fsSL "$RELEASE_SIGNER_URL" -o /tmp/key.asc; \
    fpr="$(gpg --show-keys --with-colons /tmp/key.asc | awk -F: '$1 == "fpr" { print $10; exit }')"; \
    [ "$fpr" = "$RELEASE_SIGNER_FPR" ] || { echo "release key fingerprint $fpr != $RELEASE_SIGNER_FPR" >&2; exit 1; }; \
    gpg --dearmor < /tmp/key.asc > /claude-code-release.gpg

# Grafana Agent Observability CLI (the Claude Code plugin's hooks run `agento11y claude-code hook`),
# built from its Go module at the release tag. `go install ...@vX.Y.Z` checks the module against
# the Go checksum database (sum.golang.org), so the pin is the version alone: Renovate bumps it
# (go datasource) together with AGENTO11Y_IMAGE_VERSION in agent-host/render/render.py, with no
# per-architecture archive checksums to keep in step. Cross-compiled on the build platform; the
# flags match the release's .goreleaser.yaml.
FROM --platform=$BUILDPLATFORM golang:1.27.4-bookworm@sha256:ce59b41415e2524ae99926fe1f37ce48ba8c194dcbd2a56a65436cdcefa2bd34 AS agento11y
ARG AGENTO11Y_VERSION=0.58.0
ARG TARGETOS
ARG TARGETARCH
ENV CGO_ENABLED=0 GOWORK=off GOTOOLCHAIN=auto GOFLAGS=-trimpath
# go install puts a cross-compiled binary under bin/<os>_<arch>/ and a native one under bin/.
RUN GOOS="$TARGETOS" GOARCH="$TARGETARCH" go install \
      -ldflags "-s -w -X main.version=v${AGENTO11Y_VERSION}" \
      "github.com/grafana/agento11y/plugins/agento11y/cmd/agento11y@v${AGENTO11Y_VERSION}" \
    && bin="$(go env GOPATH)/bin" \
    && mkdir -p /out \
    && if [ -f "$bin/${TARGETOS}_${TARGETARCH}/agento11y" ]; then cp "$bin/${TARGETOS}_${TARGETARCH}/agento11y" /out/; else cp "$bin/agento11y" /out/; fi

FROM node:26-bookworm-slim@sha256:c54438ba7af5c051f986abcbd084d07111a0c442343f3c27941806a4dddcb57c

# The installer is used only for a runtime agento11y_cli_version override (dev-entrypoint). It takes
# the version to install as an argument and verifies that release's archive itself, so its pin is
# independent of AGENTO11Y_VERSION and never needs moving with it.
ARG AGENTO11Y_INSTALLER_COMMIT=a9b03af481659cfbb6787946512834cd544df9c6
ARG AGENTO11Y_INSTALLER_SHA256=88419401c678f229c995cf1459b9c734a11517749e92fd7e9bcc4658e1300862
ARG PLAYWRIGHT_VERSION=1.63.0
ARG MCP_PY_VERSION=2026.8.18
ARG MCP_NODE_VERSION=2026.8.31

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Upgrade first to take Debian security fixes the base image has not been rebuilt with yet (Trivy
# gates the build).
# Minimum Bookworm jq security update; changing it invalidates cached vulnerable apt layers.
ARG JQ_MIN_VERSION=1.6-2.1+deb12u3
# Bookworm security floors for packages pulled in as dependencies (checked only when installed).
ARG APT_SECURITY_FLOORS="libexpat1:2.5.0-1+deb12u5 libbrotli1:1.0.9-2+deb12u1"
# hadolint ignore=DL3005,DL3008
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends \
       ca-certificates curl git gpgv jq libjq1 less openssl procps tini tmux \
    && dpkg --compare-versions "$(dpkg-query -W -f='${Version}' jq)" ge "$JQ_MIN_VERSION" \
    && dpkg --compare-versions "$(dpkg-query -W -f='${Version}' libjq1)" ge "$JQ_MIN_VERSION" \
    && for floor in $APT_SECURITY_FLOORS; do \
         v="$(dpkg-query -W -f='${Version}' "${floor%%:*}" 2>/dev/null || true)"; \
         [ -z "$v" ] || dpkg --compare-versions "$v" ge "${floor#*:}" \
           || { echo "${floor%%:*} $v is below ${floor#*:}" >&2; exit 1; }; \
       done \
    && rm -rf /var/lib/apt/lists/*

COPY --from=uv /uv /uvx /usr/local/bin/
COPY --from=codex /opt/codex /opt/codex
RUN ln -s /opt/codex/bin/codex /usr/local/bin/codex
COPY --from=release-key /claude-code-release.gpg /usr/share/keyrings/claude-code-release.gpg

ENV UV_TOOL_DIR=/opt/uv-tools \
    UV_TOOL_BIN_DIR=/usr/local/bin \
    UV_PYTHON_INSTALL_DIR=/opt/python \
    PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright

# Both the image's python3 and the Python environments below use the managed runtime pinned
# in uv's download catalogue. Use uv for environments and packages, not pip or ensurepip.
# Remove pip and its bundled bootstrap wheel in the installing layer so neither ships.
# The uninstall override is scoped to the interpreter this image just installed.
RUN UV_PYTHON_BIN_DIR=/usr/local/bin uv --no-config --no-cache python install --default 3.15.2 \
    && uv --no-config --no-cache --offline pip uninstall --python /usr/local/bin/python3 --break-system-packages pip \
    && stdlib="$(/usr/local/bin/python3 -IB -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')" \
    && rm -rf "$stdlib/ensurepip"

# stdio MCP servers, installed now so no session waits on a package download.
RUN uv tool install --python /usr/local/bin/python3 "mcp-server-time==${MCP_PY_VERSION}" \
    && uv tool install --python /usr/local/bin/python3 "mcp-server-fetch==${MCP_PY_VERSION}" \
    && uv tool install --python /usr/local/bin/python3 "mcp-server-git==${MCP_PY_VERSION}" \
    && npm install -g --no-fund --no-audit --ignore-scripts \
       "@modelcontextprotocol/server-sequential-thinking@${MCP_NODE_VERSION}" \
       "@modelcontextprotocol/server-memory@${MCP_NODE_VERSION}" \
    && npm cache clean --force

# Headless Chromium for the sign-in bot (gateway /device page and the Cognito hosted UI).
RUN uv venv --python /usr/local/bin/python3 /opt/login-venv \
    && uv pip install --python /opt/login-venv/bin/python "playwright==${PLAYWRIGHT_VERSION}" \
    && /opt/login-venv/bin/playwright install --with-deps chromium \
    && rm -rf /var/lib/apt/lists/* \
    && chmod -R a+rX /opt/ms-playwright

# Agent Observability CLI from the agento11y build stage above.
COPY --from=agento11y /out/agento11y /usr/local/bin/agento11y
RUN set -eu; \
    ln -sf agento11y /usr/local/bin/sigil; \
    agento11y --version; \
    curl -fsSL "https://raw.githubusercontent.com/grafana/agento11y/${AGENTO11Y_INSTALLER_COMMIT}/plugins/agento11y/scripts/install.sh" \
      -o /usr/local/lib/agento11y-install.sh; \
    echo "${AGENTO11Y_INSTALLER_SHA256}  /usr/local/lib/agento11y-install.sh" | sha256sum -c -

# The demo's own MCP server (odds, news, head-to-head history, offers), shared with the agents.
COPY apps/mcp-tools/package.json apps/mcp-tools/package-lock.json /opt/mcp-tools/
RUN npm ci --prefix /opt/mcp-tools --omit=dev --no-fund --no-audit --ignore-scripts && npm cache clean --force
COPY apps/mcp-tools/src /opt/mcp-tools/src
RUN test -f /opt/mcp-tools/src/server.mjs

# Pi and its Grafana extension are pinned together before npm is removed.
COPY apps/dev-workstation/agents/pi/package.json apps/dev-workstation/agents/pi/package-lock.json /opt/pi/
RUN npm ci --prefix /opt/pi --omit=dev --no-fund --no-audit --ignore-scripts \
    && ln -s /opt/pi/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js /usr/local/bin/pi \
    && npm cache clean --force

# npm/npx/corepack are unused from here on: the demo prompts work inside the seeded Touchline
# checkout (see agent-host/codebase) with plain `node`, never `npm install` or `npm test`. Drop
# the base image's bundled npm CLI so its own vulnerable transitive deps (pacote, sigstore,
# picomatch, ...) never ship in the image.
RUN rm -rf /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack \
    /usr/local/bin/npm /usr/local/bin/npx /usr/local/bin/corepack

COPY apps/gateway/claude-install.sh /usr/local/bin/claude-install
COPY agent-host/prompts /opt/agent-host/prompts
COPY agent-host/codebase /opt/agent-host/codebase
COPY apps/dev-workstation/bin/ /opt/agent-host/bin/
COPY apps/dev-workstation/lib/ /usr/local/lib/dev-workstation/
COPY apps/dev-workstation/agents/ /usr/local/lib/dev-workstation/agents/
COPY apps/dev-workstation/agents/codex/managed-config.toml /etc/codex/config.toml
COPY apps/dev-workstation/entrypoint.sh /usr/local/bin/dev-entrypoint

RUN chmod 0755 /usr/local/bin/claude-install /usr/local/bin/dev-entrypoint /opt/agent-host/bin/* \
    /usr/local/lib/dev-workstation/agents/*/adapter /usr/local/lib/dev-workstation/agents/claude-code/reseed \
    /opt/agent-host/codebase/seed-repo \
    && ln -s /opt/agent-host/bin/dev-login /usr/local/bin/dev-login \
    && ln -s /opt/agent-host/bin/dev-session /usr/local/bin/dev-session \
    && ln -s /opt/agent-host/bin/dev-loop /usr/local/bin/dev-loop \
    && ln -s /opt/agent-host/bin/dev-reseed /usr/local/bin/dev-reseed \
    && ln -s /opt/agent-host/bin/dev-login-link /usr/local/bin/dev-login-link \
    && ln -s /opt/agent-host/bin/pii-burst-window /usr/local/bin/pii-burst-window \
    && install -d -o node -g node /home/node/.claude /home/node/work /home/node/.local \
       /home/node/.local/bin /home/node/.local/state /home/node/.local/state/agent-host \
       /var/lib/agent-host/recent-prompts

# RECENT_PROMPTS_DIR is a volume shared by every developer container (agent-host/render), so a
# fresh named volume takes this directory's node ownership.
ENV HOME=/home/node \
    RECENT_PROMPTS_DIR=/var/lib/agent-host/recent-prompts \
    CLAUDE_CONFIG_DIR=/home/node/.claude \
    CLAUDE_CODE_CACHE=/opt/claude-code \
    NODE_EXTRA_CA_CERTS=/etc/agent-host/ca.pem \
    PATH=/home/node/.local/bin:/usr/local/bin:/usr/bin:/bin \
    DISABLE_AUTOUPDATER=1 \
    AGENTO11Y_ANONYMOUS_USAGE_STATS=disabled \
    PROMPTS_DIR=/opt/agent-host/prompts

USER 1000:1000
WORKDIR /home/node/work
RUN python3 -IB -c 'import sys; raise SystemExit(sys.version_info[:2] != (3, 15))' \
    && python3 -IB -c 'from importlib.util import find_spec; remaining = [name for name in ("pip", "ensurepip") if find_spec(name) is not None]; raise SystemExit("Unexpected bootstrap modules: " + ", ".join(remaining) if remaining else 0)'
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/dev-entrypoint"]
