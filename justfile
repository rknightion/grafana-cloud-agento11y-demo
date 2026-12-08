set shell := ["bash", "-euo", "pipefail", "-c"]

# image name => "<build context> <Dockerfile>"
images := "agents:apps:apps/agents/Dockerfile site:apps:apps/site/Dockerfile site-browser:apps:apps/site/Dockerfile.browser mcp-tools:apps:apps/mcp-tools/Dockerfile gateway:apps/gateway:apps/gateway/Dockerfile dev-workstation:.:apps/dev-workstation/Dockerfile regulatory:apps:apps/regulatory/Dockerfile"

# List recipes
default:
    @just --list

# Install Python and Node dependencies, hooks and infrastructure tooling
setup:
    uv sync --locked
    pre-commit install --hook-type pre-commit --hook-type commit-msg
    just _setup-dependencies

_setup-dependencies:
    for app in agents site mcp-tools regulatory; do (cd apps/$app && npm ci); done
    npm ci --prefix apps/dev-workstation/agents/pi --ignore-scripts
    for dir in terraform examples/*; do tofu -chdir="$dir" init -backend=false -input=false; done
    helm dependency build charts/touchline
    helm dependency build charts/regulatory

# Format Python, Terraform and Node sources
[group('check')]
fmt:
    uv run --locked ruff format .
    tofu fmt -recursive terraform examples
    for app in agents site mcp-tools regulatory; do (cd apps/$app && npx --no-install prettier --write . 2>/dev/null || true); done

# Fail if anything is unformatted
[group('check')]
fmt-check:
    uv run --locked ruff format --check .
    tofu fmt -recursive -check terraform examples

# Lint Python, workflows, Terraform, Dockerfiles, Helm, rendered manifests and shell
[group('check')]
lint:
    uv run --locked ruff check .
    actionlint -color
    for dir in terraform examples/*; do tofu -chdir="$dir" validate; done
    tofu -chdir=terraform test
    uv run --locked python tools/check_use_case_plan.py
    tflint --chdir=terraform
    git ls-files -co --exclude-standard -z '*Dockerfile' '*Dockerfile.*' ':!*.dockerignore' | xargs -0 -r hadolint
    helm lint charts/touchline -f charts/touchline/ci/test-values.yaml
    helm template touchline charts/touchline -f charts/touchline/ci/test-values.yaml | kubeconform -strict -summary -
    # The images drop the npm CLI (docs/security.md), so no container may exec npm or npx.
    ! helm template touchline charts/touchline -f charts/touchline/ci/test-values.yaml | grep -nE 'command: \["(npm|npx)"'
    helm lint charts/regulatory -f charts/regulatory/ci/test-values.yaml
    helm template dossier charts/regulatory -f charts/regulatory/ci/test-values.yaml | kubeconform -strict -summary -
    ! helm template dossier charts/regulatory -f charts/regulatory/ci/test-values.yaml | grep -nE 'command: \["(npm|npx)"'
    git ls-files -co --exclude-standard -z | uv run --locked python -c 'import pathlib, re, subprocess, sys; shebang = re.compile(rb"^#!.*(?:/|env\s+)(?:ba|da|k|z)?sh(?:\s|$)"); files = [p.decode() for p in sys.stdin.buffer.read().split(b"\0") if p]; sel = []; [sel.append(p) for p in files if p.endswith(".sh") or (pathlib.Path(p).is_file() and shebang.match(pathlib.Path(p).read_bytes().splitlines()[0] if pathlib.Path(p).stat().st_size else b""))]; sys.exit(subprocess.run(["shellcheck", *sel]).returncode if sel else 0)'
    uv run --locked python tools/scrub_check.py

# Check Python types, including the extensionless workstation login command
[group('check')]
typecheck:
    uv run --locked ty check . apps/dev-workstation/bin/dev-login

# Run the Node and Python test suites
[group('check')]
test:
    for app in agents site mcp-tools regulatory; do (cd apps/$app && npm test); done
    uv run --locked python -m unittest discover -s agent-host/render -p 'test_*.py'
    uv run --locked python -m unittest discover -s apps/dev-workstation/tests -p '*_test.py'
    uv run --locked python -m unittest discover -s apps/dev-workstation/agents/pi -p 'test_*.py'

# The pre-commit gate: formatting, lint and tests
[group('check')]
check: fmt-check lint typecheck test

# Grow a corpus (kind: reader-persona|reader-intent|dev-team|dev-scenario) into a review file (docs/traffic-corpus.md)
[group('dev')]
corpus-grow kind name count="10" max_usd="0.50":
    node apps/agents/corpus-gen/grow.mjs --kind {{ kind }} --name {{ name }} --count {{ count }} --max-usd {{ max_usd }}

# Merge a review file's "accepted" candidates into the committed corpora (docs/traffic-corpus.md)
[group('dev')]
corpus-accept file:
    node apps/agents/corpus-gen/accept.mjs {{ file }}

# check plus image builds (needs a Docker daemon)
[group('check')]
ci: check
    # Docker daemon: build every image for the host architecture, no push
    for spec in {{ images }}; do IFS=: read -r name ctx file <<<"$spec"; docker build -t local/$name -f "$file" "$ctx"; done

# Build multi-arch images and push them to REGISTRY (e.g. a private ECR mirror). PREFIX is
# prepended to every image name (registry/prefix<name>); pass "" for a mirror whose repositories
# are already registry/<name> with no shared prefix (e.g. an ECR mirror at registry/<acct-repo>).
[group('build')]
images-push registry tag="dev" prefix="gc-agento11y-":
    # Multi-platform builds need a docker-container builder; create a dedicated one if missing.
    docker buildx inspect grafana-cloud-agento11y-demo-multiarch >/dev/null 2>&1 || docker buildx create --name grafana-cloud-agento11y-demo-multiarch --driver docker-container >/dev/null
    for spec in {{ images }}; do IFS=: read -r name ctx file <<<"$spec"; docker buildx build --builder grafana-cloud-agento11y-demo-multiarch --platform linux/amd64,linux/arm64 -t {{ registry }}/{{ prefix }}$name:{{ tag }} -f "$file" --push "$ctx"; done

# Render the chart to plain manifests for kubectl users (VALUES from `terraform output -raw chart_values`)
[group('gen')]
render values="charts/touchline/ci/test-values.yaml":
    mkdir -p deploy/kubectl/rendered
    helm template touchline charts/touchline -f {{ values }} > deploy/kubectl/rendered/touchline.yaml

# Print each developer's gateway sign-in link from the agent host (manual login fallback)
[group('infra')]
login-developers dir="examples/complete":
    #!/usr/bin/env bash
    set -euo pipefail
    id=$(tofu -chdir={{ dir }} output -raw agent_host_instance_id)
    aws ssm start-session --target "$id" --document-name AWS-StartInteractiveCommand --parameters command="sudo agent-host-login-links"

# Open the gateway admin UI through an SSM port-forward on localhost:8443
[group('infra')]
gateway-tunnel dir="examples/complete":
    #!/usr/bin/env bash
    set -euo pipefail
    id=$(tofu -chdir={{ dir }} output -raw agent_host_instance_id)
    aws ssm start-session --target "$id" --document-name AWS-StartPortForwardingSession --parameters portNumber=8443,localPortNumber=8443

# Forward the gateway to localhost:443 and open a throwaway Chrome/Chromium that trusts only the gateway's certificate
[group('infra')]
login-tunnel dir="examples/complete":
    #!/usr/bin/env bash
    set -euo pipefail
    id=$(tofu -chdir={{ dir }} output -raw agent_host_instance_id)
    host=$(tofu -chdir={{ dir }} output -raw gateway_url); host=${host#https://}; host=${host%%/*}
    # SPKI pin of the gateway's leaf certificate: base64(SHA-256(SubjectPublicKeyInfo)).
    pin=$(tofu -chdir={{ dir }} output -raw gateway_cert_pem | openssl x509 -noout -pubkey \
      | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64)
    profile=$(mktemp -d "${TMPDIR:-/tmp}/gateway-login.XXXXXX")
    # The browser trusts this one key and resolves the gateway name to the tunnel, for this
    # profile only: nothing is added to /etc/hosts or to any system or browser trust store.
    flags=(--user-data-dir="$profile" --ignore-certificate-errors-spki-list="$pin"
      --host-resolver-rules="MAP $host 127.0.0.1" --no-first-run --no-default-browser-check)
    browser=""
    for b in "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
             "/Applications/Chromium.app/Contents/MacOS/Chromium" \
             "$HOME/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" \
             "$HOME/Applications/Chromium.app/Contents/MacOS/Chromium"; do
      if [[ -x "$b" ]]; then browser=$b; break; fi
    done
    if [[ -z "$browser" ]]; then
      for b in google-chrome google-chrome-stable chromium chromium-browser; do
        if command -v "$b" >/dev/null; then browser=$(command -v "$b"); break; fi
      done
    fi
    echo "gateway ${host}, leaf certificate SPKI pin sha256/${pin}"
    bpid=""
    if [[ -n "$browser" ]]; then
      "$browser" "${flags[@]}" about:blank >/dev/null 2>&1 &
      bpid=$!
      echo "Opened a throwaway browser profile in ${profile}; paste each developer's sign-in link there."
    else
      echo "No Chrome or Chromium found. Start one yourself with:"
      printf '  <chrome>'; printf ' %q' "${flags[@]}"; echo
    fi
    cleanup() {
      if [[ -n "$bpid" ]]; then kill "$bpid" 2>/dev/null || true; fi
      rm -rf -- "$profile"
    }
    trap cleanup EXIT
    echo "Forwarding localhost:443 to the gateway; Ctrl-C closes the tunnel, the browser and its profile."
    aws ssm start-session --target "$id" --document-name AWS-StartPortForwardingSession --parameters portNumber=8443,localPortNumber=443

# Render regulatory manifests from chart_values_regulatory (or the CI fixture by default).
[group('gen')]
render-regulatory values="charts/regulatory/ci/test-values.yaml":
    mkdir -p deploy/kubectl/rendered
    helm template dossier charts/regulatory -f {{ values }} > deploy/kubectl/rendered/regulatory.yaml

# GitHub issues and the rknightion Project; maintainers only (needs the tracker tools and credentials)
[group('tracker')]
[positional-arguments]
tracker *args:
    #!/usr/bin/env bash
    set -euo pipefail
    export TRACKER_REPO=rknightion/grafana-cloud-agento11y-demo TRACKER_PROJECT_OWNER=rknightion TRACKER_PROJECT=7
    export TRACKER_ISSUE_IDENTITY=app TRACKER_PROJECT_IDENTITY=user
    exec tracker-with-token "$@"

# print the issue a legacy board id (AIO-0001) became
[group('tracker')]
issue id:
    TRACKER_REPO=rknightion/grafana-cloud-agento11y-demo tracker legacy {{ quote(id) }}
