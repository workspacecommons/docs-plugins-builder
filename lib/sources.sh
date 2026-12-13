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

# Joins one plugin list (yq emits each entry as compact JSON, one per line)
# into the space-separated token string the bake args and the tag hash
# share: published specifiers pass through verbatim, git entries become
# <url>@<sha>#<subdirectory> with the ref resolved on every run, local
# entries a sha256 of their files. Only published tokens are pin-checked:
# a git ref pins by the SHA it resolves to and a local folder by its
# content digest, not by a version string, so the relaxation lives here
# instead of inside validate_plugin_pins.
read_plugins() {
  local list="$1" entry kind url ref sha subdir token out="" pins=""
  while IFS= read -r entry; do
    subdir=""
    kind=$(classify_plugin_entry "$entry") || return 1
    case "$kind" in
      published)
        token=$entry
        pins="$pins $token"
        ;;
      git)
        url=$(sed -n 's/.*"git":"\([^"]*\)".*/\1/p' <<< "$entry")
        ref=$(sed -n 's/.*"ref":"\([^"]*\)".*/\1/p' <<< "$entry")
        subdir=$(sed -n 's/.*"subdirectory":"\([^"]*\)".*/\1/p' <<< "$entry")
        [[ -n "$ref" ]] || { printf 'error: plugin entry %s is missing its ref\n' "$entry" >&2; return 1; }
        sha=$(resolve_git_ref "$url" "$ref") || return 1
        token="$url@$sha"
        if [[ -n "$subdir" ]]; then
          token="$token#$subdir"
        fi
        ;;
      local)
        path=$(sed -n 's/.*"path":"\([^"]*\)".*/\1/p' <<< "$entry")
        subdir=$(sed -n 's/.*"subdirectory":"\([^"]*\)".*/\1/p' <<< "$entry")
        token=$(hash_local_plugin "$path" "$subdir") || return 1
        ;;
    esac
    out="$out $token"
  done < <(yaml -o=json -I 0 "$list // [] | .[]")
  validate_plugin_pins "${pins# }" || return 1
  printf '%s\n' "${out# }"
}

# Prints the path of every local source in one plugin list, one per line,
# mirroring read_plugins' per-entry dispatch: a local entry must be
# recognized where its keys are visible, its resolved content hash alone
# gives no clue.
local_plugin_paths() {
  local list="$1" entry kind path
  while IFS= read -r entry; do
    kind=$(classify_plugin_entry "$entry") || return 1
    if [[ "$kind" == local ]]; then
      path=$(sed -n 's/.*"path":"\([^"]*\)".*/\1/p' <<< "$entry")
      printf '%s\n' "$path"
    fi
  done < <(yaml -o=json -I 0 "$list // [] | .[]")
}

load_env() {
  [[ -f "$CONFIG_FILE" ]] || { printf 'error: %s not found\n' "$CONFIG_FILE" >&2; return 1; }
  NAME=$(yaml '.name // ""')
  DOCS_REPOSITORY=$(yaml '.docs.repository // ""')
  DOCS_VERSION=$(yaml '.docs.version // ""')
  BACKEND_PLUGINS=$(read_plugins '.plugins.backend') || return 1
  FRONTEND_PLUGINS=$(read_plugins '.plugins.frontend') || return 1
  # A local plugin packs from an unversioned folder, so push refuses such a
  # build before login; the paths are flag and refusal text in one, kept
  # apart from UNRELEASED so the two refuse conditions never merge.
  LOCAL_PLUGINS=$({ local_plugin_paths '.plugins.backend'; local_plugin_paths '.plugins.frontend'; } | tr '\n' ' ') || return 1
  PLUGIN_APPS=$(yaml '.apps // [] | join(" ")')
  # REGISTRY exported in the calling environment (CI) outranks the file.
  if [[ -z "${REGISTRY+x}" ]]; then
    REGISTRY=$(yaml '.registry // ""')
  fi
  [[ -n "$NAME" ]] || { printf 'error: %s is missing "name"\n' "$CONFIG_FILE" >&2; return 1; }
  [[ -n "$DOCS_REPOSITORY" ]] || { printf 'error: %s is missing "docs.repository"\n' "$CONFIG_FILE" >&2; return 1; }
  classify_docs_version "$DOCS_VERSION" > /dev/null
  export NAME DOCS_REPOSITORY DOCS_VERSION BACKEND_PLUGINS FRONTEND_PLUGINS PLUGIN_APPS REGISTRY LOCAL_PLUGINS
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

# Packed form of one plugin list, iterated the way read_plugins iterates
# it: published specifiers (already exact pins) pass through verbatim, each
# git or local entry is materialized and packed into .builder/plugins/.
# Only build calls this; a preview must not run npm pack or pip wheel,
# which is why plan keeps the resolved references instead.
pack_plugin_list() {
  local list="$1" kind="$2" resolved="${3:-}" entries entry entry_kind url ref subdir path sha src tmp tok
  local args="" idx=0
  local -a resolved_arr=()
  if [[ -n "$resolved" ]]; then
    read -r -a resolved_arr <<< "$resolved"
  fi
  entries=$(yaml -o=json -I 0 "$list // [] | .[]") || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    subdir=""
    entry_kind=$(classify_plugin_entry "$entry") || return 1
    case "$entry_kind" in
      published)
        args="$args $entry"
        ;;
      git)
        url=$(sed -n 's/.*"git":"\([^"]*\)".*/\1/p' <<< "$entry")
        ref=$(sed -n 's/.*"ref":"\([^"]*\)".*/\1/p' <<< "$entry")
        subdir=$(sed -n 's/.*"subdirectory":"\([^"]*\)".*/\1/p' <<< "$entry")
        if [[ -n "$resolved" ]]; then
          tok="${resolved_arr[$idx]:-}"
          if [[ "$tok" != "$url@"* ]]; then
            printf 'error: resolved plugin token mismatch for %s (got "%s")\n' "$url" "$tok" >&2
            return 1
          fi
          tok="${tok%%#*}"
          sha="${tok##*@}"
          if ! [[ "$sha" =~ ^[0-9a-f]{40}$ ]]; then
            printf 'error: invalid resolved commit SHA "%s" for %s\n' "$sha" "$url" >&2
            return 1
          fi
        else
          sha=$(resolve_git_ref "$url" "$ref") || return 1
        fi
        tmp=$(materialize_git_source "$url" "$sha" "$subdir") || return 1
        src="$tmp${subdir:+/$subdir}"
        args="$args $(pack_plugin_source "$src" "$kind")" || { rm -rf "$tmp"; return 1; }
        rm -rf "$tmp"
        ;;
      local)
        path=$(sed -n 's/.*"path":"\([^"]*\)".*/\1/p' <<< "$entry")
        subdir=$(sed -n 's/.*"subdirectory":"\([^"]*\)".*/\1/p' <<< "$entry")
        src=$(local_plugin_path "$path" "$subdir") || return 1
        # npm pack and pip wheel write build metadata into their source, so
        # a local plugin packs from a throwaway copy, never in place.
        tmp=$(mktemp -d) || return 1
        tar -C "$src" --exclude=.git --exclude=node_modules -cf - . \
          | tar -C "$tmp" -xf - || { rm -rf "$tmp"; return 1; }
        args="$args $(pack_plugin_source "$tmp" "$kind")" || { rm -rf "$tmp"; return 1; }
        rm -rf "$tmp"
        ;;
    esac
    idx=$((idx + 1))
  done <<< "$entries"
  printf '%s\n' "${args# }"
}

# Materializes a plugin git source at its resolved SHA into a throwaway
# folder and prints it: clone --branch cannot take a bare 40-hex SHA, so
# the one-commit fetch resolve_git_ref uses is repeated into a checkout
# that stays. The caller removes the folder once it has been packed.
materialize_git_source() {
  local url="$1" sha="$2" subdir="$3" tmp
  tmp=$(mktemp -d)
  git init -q "$tmp"
  git -C "$tmp" fetch -q --depth=1 "$url" "$sha" || {
    rm -rf "$tmp"
    printf 'error: could not fetch %s at %s\n' "$url" "$sha" >&2
    return 1
  }
  git -C "$tmp" checkout -q FETCH_HEAD
  if [[ -n "$subdir" && ! -d "$tmp/$subdir" ]]; then
    rm -rf "$tmp"
    printf 'error: subdirectory %s not found in %s\n' "$subdir" "$url" >&2
    return 1
  fi
  printf '%s\n' "$tmp"
}

# Packs one source folder into .builder/plugins/ and prints the bake
# argument it yields: /plugins/<wheel> for a backend entry, <name>@/plugins/
# <tarball> for a frontend one, the name and filename read from the pack
# tool's own output, never by extracting the archive. The container runs as
# the calling user (its HOME moved out of /root) so the build metadata the
# tools write stays deletable by the host; the source mount must be
# writable, which is why pack_plugin_list packs a local entry from a copy.
pack_plugin_source() {
  local src="$1" kind="$2" json name filename out_tmp artifact
  local -a wheels
  out_tmp=$(mktemp -d) || return 1
  if [[ "$kind" == frontend ]]; then
    json=$(docker run --rm --cap-drop=ALL --security-opt=no-new-privileges \
      --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -v "$src:/work/src" \
      -v "$out_tmp:/work/out" \
      "$NODE_IMAGE" sh -c "cd /work/src && npm pack --pack-destination /work/out --json") || { rm -rf "$out_tmp"; return 1; }
    name=$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$json")
    filename=$(sed -n 's/.*"filename"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$json")
    if [[ -z "$name" || -z "$filename" || "$filename" == */* || ! -f "$out_tmp/$filename" || -L "$out_tmp/$filename" ]]; then
      rm -rf "$out_tmp"
      printf 'error: npm pack wrote no valid package name or tarball filename for %s\n' "$src" >&2
      return 1
    fi
    if [[ -e "$PLUGINS_DIR/$filename" ]]; then
      rm -rf "$out_tmp"
      printf 'error: duplicate packed frontend artifact %s\n' "$filename" >&2
      return 1
    fi
    mv "$out_tmp/$filename" "$PLUGINS_DIR/$filename" || { rm -rf "$out_tmp"; return 1; }
    rm -rf "$out_tmp"
    printf '%s@/plugins/%s\n' "$name" "$filename"
  else
    # Pack into an isolated directory so the single wheel can be detected
    # portably on Linux and macOS without GNU find -printf.
    docker run --rm --cap-drop=ALL --security-opt=no-new-privileges \
      --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -v "$src:/work/src" \
      -v "$out_tmp:/work/out" \
      "$PYTHON_IMAGE" sh -c "cd /work/src && python -m pip wheel --no-deps -w /work/out ." > /dev/null || { rm -rf "$out_tmp"; return 1; }
    shopt -s nullglob
    wheels=("$out_tmp"/*.whl)
    shopt -u nullglob
    if [[ "${#wheels[@]}" -ne 1 || ! -f "${wheels[0]}" || -L "${wheels[0]}" ]]; then
      rm -rf "$out_tmp"
      printf 'error: pip wheel wrote no single regular wheel for %s\n' "$src" >&2
      return 1
    fi
    artifact=$(basename "${wheels[0]}")
    if [[ -e "$PLUGINS_DIR/$artifact" ]]; then
      rm -rf "$out_tmp"
      printf 'error: duplicate packed backend wheel %s\n' "$artifact" >&2
      return 1
    fi
    mv "${wheels[0]}" "$PLUGINS_DIR/$artifact" || { rm -rf "$out_tmp"; return 1; }
    rm -rf "$out_tmp"
    printf '/plugins/%s\n' "$artifact"
  fi
}

# The build-only entry point: wipes .builder/plugins/ so no stale artifact
# leaks into the bake context, packs every git/local source of both lists
# into it, and exports BACKEND_PLUGIN_ARGS / FRONTEND_PLUGIN_ARGS for the
# Docs Dockerfiles while preserving BACKEND_PLUGINS / FRONTEND_PLUGINS so
# OCI labels keep the resolved commit SHAs and content digests.
pack_plugins() {
  rm -rf "$PLUGINS_DIR"
  mkdir -p "$PLUGINS_DIR"
  BACKEND_PLUGIN_ARGS=$(pack_plugin_list '.plugins.backend' backend "${BACKEND_PLUGINS:-}") || return 1
  FRONTEND_PLUGIN_ARGS=$(pack_plugin_list '.plugins.frontend' frontend "${FRONTEND_PLUGINS:-}") || return 1
  export BACKEND_PLUGIN_ARGS FRONTEND_PLUGIN_ARGS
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
