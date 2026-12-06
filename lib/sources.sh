# shellcheck shell=bash
# Helpers of ./builder that read builder.yaml (through yq) and resolve Docs and
# plugin references (through git): the part that touches the outside world
# before any image is built.

# Reads one builder.yaml value through the pinned yq image; lists come back
# joined by spaces, the form the Dockerfile build args consume downstream.
yaml() {
  local host_path="$CONFIG_FILE"
  [[ "$host_path" == /* ]] || host_path="$PWD/$host_path"
  docker run --rm -v "$host_path:/work/config.yaml" "$YQ_IMAGE" -r "$@" /work/config.yaml
}

# Joins one plugin list into the space-separated string the bake args and the
# tag hash share, refusing any entry that does not pin an exact version.
read_plugins() {
  local list="$1" out
  out=$(yaml "$list // [] | join(\" \")") || return 1
  validate_plugin_pins "$out" || return 1
  printf '%s\n' "$out"
}

load_env() {
  [[ -f "$CONFIG_FILE" ]] || { printf 'error: %s not found\n' "$CONFIG_FILE" >&2; return 1; }
  NAME=$(yaml '.name // ""')
  DOCS_REPOSITORY=$(yaml '.docs.repository // ""')
  DOCS_VERSION=$(yaml '.docs.version // ""')
  BACKEND_PLUGINS=$(read_plugins '.plugins.backend') || return 1
  FRONTEND_PLUGINS=$(read_plugins '.plugins.frontend') || return 1
  PLUGIN_APPS=$(yaml '.apps // [] | join(" ")')
  # REGISTRY exported in the calling environment (CI) outranks the file.
  if [[ ! -v REGISTRY ]]; then
    REGISTRY=$(yaml '.registry // ""')
  fi
  [[ -n "$NAME" ]] || { printf 'error: %s is missing "name"\n' "$CONFIG_FILE" >&2; return 1; }
  [[ -n "$DOCS_REPOSITORY" ]] || { printf 'error: %s is missing "docs.repository"\n' "$CONFIG_FILE" >&2; return 1; }
  classify_docs_version "$DOCS_VERSION" > /dev/null
  export NAME DOCS_REPOSITORY DOCS_VERSION BACKEND_PLUGINS FRONTEND_PLUGINS PLUGIN_APPS REGISTRY
}

# Resolves <ref> in <repo> to a full commit SHA: a bare 40-hex value is
# confirmed by a one-commit fetch into a throwaway git init and returned
# unchanged (`git ls-remote` lists refs, not arbitrary commits); any other
# ref goes through ls-remote, which only peels an annotated tag when its
# ^{} pattern is asked for, so both patterns are passed and the peeled
# line wins.
resolve_git_ref() {
  local repo="$1" ref="$2" kind out sha tmp
  kind=$(classify_git_ref "$ref")
  if [[ "$kind" == ref ]]; then
    out=$(git ls-remote "$repo" "$ref" "$ref^{}")
    sha=$(printf '%s\n' "$out" | awk '$2 ~ /\^\{\}$/ {p=$1} $2 !~ /\^\{\}$/ {l=$1} END {print (p ? p : l)}')
    [[ -n "$sha" ]] || { printf 'error: %s not found in %s\n' "$ref" "$repo" >&2; return 1; }
    printf '%s\n' "$sha"
  else
    tmp=$(mktemp -d)
    git init -q "$tmp"
    if ! git -C "$tmp" fetch -q --depth=1 "$repo" "$ref" 2> /dev/null; then
      rm -rf "$tmp"
      printf 'error: commit %s not found in %s\n' "$ref" "$repo" >&2
      return 1
    fi
    rm -rf "$tmp"
    printf '%s\n' "$ref"
  fi
}

# A semver resolves as the peeled tag v<version>; a bare SHA is verified by
# resolve_git_ref's fetch path, shared with plugin refs.
resolve_docs_sha() {
  local repo="$1" version="$2"
  if [[ "$(classify_docs_version "$version")" == semver ]]; then
    resolve_git_ref "$repo" "refs/tags/v$version"
  else
    resolve_git_ref "$repo" "$version"
  fi
}

# org.opencontainers.image.source: GITHUB_REPOSITORY (owner/repo in CI)
# outranks the local-only SOURCE_URL override; empty when neither is set,
# which build refuses and plan (a print-only preview) tolerates.
resolve_source_url() {
  if [[ -n "${GITHUB_REPOSITORY:-}" ]]; then
    printf 'https://github.com/%s\n' "$GITHUB_REPOSITORY"
  else
    printf '%s\n' "${SOURCE_URL:-}"
  fi
}
