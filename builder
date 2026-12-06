#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
CONFIG_FILE="${BUILDER_YAML:-builder.yaml}"
# yq runs from its pinned image so every fork parses the same way; Docker
# is already the hard dependency, so this adds no host install.
YQ_IMAGE="mikefarah/yq:4.44.3"
# The helpers live in lib/ so that no single file outgrows the 400-line budget.
# shellcheck source=lib/pure.sh
source lib/pure.sh
# shellcheck source=lib/sources.sh
source lib/sources.sh

usage() { printf 'Usage: ./builder {plan | build | test}\n' >&2; }

# Resolve the Docs commit, compute the tag and export every variable
# docker-bake.hcl consumes, once for plan and build so the two commands
# derive tags, image names and label values in exactly one place.
prepare_bake() {
  local kind
  load_env
  DOCS_SHA=$(resolve_docs_sha "$DOCS_REPOSITORY" "$DOCS_VERSION") || return 1
  TAG=$(compute_tag "$DOCS_VERSION" "$DOCS_SHA" "$NAME" "$BACKEND_PLUGINS" "$FRONTEND_PLUGINS")
  VERSION="$DOCS_VERSION"
  UNRELEASED=""
  kind=$(classify_docs_version "$DOCS_VERSION") || return 1
  [[ "$kind" == sha ]] && UNRELEASED="$DOCS_SHA"
  export DOCS_REPOSITORY DOCS_SHA BACKEND_PLUGINS FRONTEND_PLUGINS \
    REGISTRY TAG VERSION SOURCE_URL UNRELEASED NAME
}

# Preview of `build`'s inputs; run it before spending time on a docker build.
plan() {
  local backend_image frontend_image
  prepare_bake || return 1
  SOURCE_URL=$(resolve_source_url)
  export SOURCE_URL
  backend_image="${REGISTRY:+$REGISTRY/}docs-backend:${TAG}"
  frontend_image="${REGISTRY:+$REGISTRY/}docs-frontend:${TAG}"
  printf 'DOCS_SHA: %s\n' "$DOCS_SHA"
  printf 'docs-backend image: %s\n' "$backend_image"
  printf 'docs-frontend image: %s\n' "$frontend_image"
  printf 'DOCS_BACKEND_PLUGINS=%s\n' "$BACKEND_PLUGINS"
  printf 'DOCS_FRONTEND_PLUGINS=%s\n' "$FRONTEND_PLUGINS"
  if [[ "$(classify_docs_version "$DOCS_VERSION")" == sha ]]; then
    printf 'WARNING: DOCS_VERSION %s is an unreleased commit; images are tagged <short-sha>-<name>-<hash>\n' "$DOCS_VERSION"
  fi
  docker buildx bake --print -f docker-bake.hcl
}

# Never clone: BuildKit fetches the remote context itself. docker-bake.hcl
# declares the targets, labels and tags; the script supplies them as the
# exported variables above and runs the whole build in one bake call.
build() {
  local backend_image frontend_image
  prepare_bake || return 1
  SOURCE_URL=$(resolve_source_url)
  export SOURCE_URL
  if [[ -z "$SOURCE_URL" ]]; then
    printf 'error: set GITHUB_REPOSITORY or SOURCE_URL to label org.opencontainers.image.source\n' >&2
    return 1
  fi
  docker buildx bake --load -f docker-bake.hcl default
  backend_image="${REGISTRY:+$REGISTRY/}docs-backend:${TAG}"
  frontend_image="${REGISTRY:+$REGISTRY/}docs-frontend:${TAG}"
  printf 'built %s and %s\n' "$backend_image" "$frontend_image"
}

# Bake the backend-development target and run TEST_COMMAND inside it, so test
# code never reaches the production images `build` tagged.
test() {
  if [[ -z "${TEST_COMMAND:-}" ]]; then
    printf 'TEST_COMMAND unset; skipping test\n'
    return 0
  fi
  prepare_bake || return 1
  SOURCE_URL=$(resolve_source_url)
  export SOURCE_URL
  docker buildx bake --load -f docker-bake.hcl backend-test
  # TEST_COMMAND is an arbitrary shell command, not the image entrypoint.
  docker run --rm --entrypoint sh docs-backend-development:latest -c "$TEST_COMMAND"
}

# Dispatch only when executed, so the bats suite can source the helpers.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  case "${1:-}" in
    plan) plan ;;
    build) build ;;
    test) test ;;
    *) usage && exit 1 ;;
  esac
fi
