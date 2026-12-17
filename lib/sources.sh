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
# Reads one plugin list from builder.yaml as compact JSON lines, refusing a
# non-sequence value (including YAML `false` or a bare scalar).
read_plugin_entries() {
  local list="$1"
  yaml -o=json -I 0 "$list | select(tag == \"!!null\" or tag == \"!!seq\" or error(\"$list must be a YAML list\")) | (. // []) | .[]"
}

validate_plugins_section() {
  yaml '.plugins | select(tag == "!!null" or tag == "!!map" or error(".plugins must be a YAML mapping")) | (. // {}) | keys | map(select(. != "backend" and . != "frontend")) | select(length == 0 or error("unknown key(s) under .plugins: " + join(", ")))' > /dev/null
}

read_plugins() {
  local list="$1" entries entry kind url ref sha subdir path token out="" pins=""
  entries=$(read_plugin_entries "$list") || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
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
        validate_git_url "$url" || return 1
        validate_git_ref "$ref" || return 1
        if [[ -n "$subdir" ]] && { [[ "$subdir" == /* || "$subdir" == ".." || "$subdir" == ../* || "$subdir" == */.. || "$subdir" == */../* ]] || [[ "$subdir" =~ [[:space:][:cntrl:]] ]]; }; then
          printf 'error: subdirectory "%s" must be a relative path without whitespace inside the source root\n' "$subdir" >&2
          return 1
        fi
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
  done <<< "$entries"
  validate_plugin_pins "${pins# }" || return 1
  printf '%s\n' "${out# }"
}

# Prints the path of every local source in one plugin list, one per line,
# mirroring read_plugins' per-entry dispatch: a local entry must be
# recognized where its keys are visible, its resolved content hash alone
# gives no clue.
local_plugin_paths() {
  local list="$1" entries entry kind path
  entries=$(read_plugin_entries "$list") || return 1
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    kind=$(classify_plugin_entry "$entry") || return 1
    if [[ "$kind" == local ]]; then
      path=$(sed -n 's/.*"path":"\([^"]*\)".*/\1/p' <<< "$entry")
      printf '%s\n' "$path"
    fi
  done <<< "$entries"
}

load_env() {
  local local_backend local_frontend
  [[ -f "$CONFIG_FILE" ]] || { printf 'error: %s not found\n' "$CONFIG_FILE" >&2; return 1; }
  NAME=$(yaml '.name // ""') || return 1
  DOCS_REPOSITORY=$(yaml '.docs.repository // ""') || return 1
  DOCS_VERSION=$(yaml '.docs.version // ""') || return 1
  PLUGIN_APPS=$(yaml '.apps // [] | join(" ")') || return 1
  # REGISTRY exported in the calling environment (CI) outranks the file.
  if [[ -z "${REGISTRY+x}" ]]; then
    REGISTRY=$(yaml '.registry // ""') || return 1
  fi
  [[ -n "$NAME" ]] || { printf 'error: %s is missing "name"\n' "$CONFIG_FILE" >&2; return 1; }
  [[ -n "$DOCS_REPOSITORY" ]] || { printf 'error: %s is missing "docs.repository"\n' "$CONFIG_FILE" >&2; return 1; }
  validate_docs_repository "$DOCS_REPOSITORY" || return 1
  classify_docs_version "$DOCS_VERSION" > /dev/null || return 1
  validate_plugins_section || return 1
  BACKEND_PLUGINS=$(read_plugins '.plugins.backend') || return 1
  FRONTEND_PLUGINS=$(read_plugins '.plugins.frontend') || return 1
  # A local plugin packs from an unversioned folder, so push refuses such a
  # build before login; the paths are flag and refusal text in one, kept
  # apart from UNRELEASED so the two refuse conditions never merge.
  local_backend=$(local_plugin_paths '.plugins.backend') || return 1
  local_frontend=$(local_plugin_paths '.plugins.frontend') || return 1
  LOCAL_PLUGINS=$(printf '%s\n%s\n' "$local_backend" "$local_frontend" | awk '/./' | tr '\n' ' ') || return 1
  LOCAL_PLUGINS="${LOCAL_PLUGINS% }"
  export NAME DOCS_REPOSITORY DOCS_VERSION BACKEND_PLUGINS FRONTEND_PLUGINS PLUGIN_APPS REGISTRY LOCAL_PLUGINS
}

# Resolves <ref> in <repo> to a full commit SHA: a bare 40-hex value is
# confirmed by a one-commit fetch into a throwaway git init and returned
# unchanged (`git ls-remote` lists refs, not arbitrary commits); any other
# ref goes through ls-remote against exact branch/tag refspecs, refusing
# ambiguous branch+tag collisions and preferring peeled annotated tags.
resolve_git_ref() {
  local repo="$1" ref="$2" kind out sha tmp head_sha tag_sha peeled_sha partial_sha partial_peeled_sha line_sha line_ref
  local expected_head="" expected_tag="" expected_peeled="" expected_partial="" expected_partial_peeled=""
  local -a patterns
  validate_git_url "$repo" || return 1
  validate_git_ref "$ref" || return 1
  kind=$(classify_git_ref "$ref")
  if [[ "$kind" == ref ]]; then
    if [[ "$ref" == HEAD ]]; then
      expected_head="HEAD"
      patterns=("HEAD")
    elif [[ "$ref" == refs/* ]]; then
      expected_tag="$ref"
      expected_peeled="$ref^{}"
      patterns=("$ref" "$ref^{}")
    else
      expected_head="refs/heads/$ref"
      expected_tag="refs/tags/$ref"
      expected_peeled="refs/tags/$ref^{}"
      patterns=("$expected_head" "$expected_tag" "$expected_peeled")
      if [[ "$ref" == */* ]]; then
        expected_partial="refs/$ref"
        expected_partial_peeled="refs/$ref^{}"
        patterns+=("$expected_partial" "$expected_partial_peeled")
      fi
    fi
    out=$(git -c protocol.file.allow=never -c protocol.ext.allow=never ls-remote -- "$repo" "${patterns[@]}") || return 1
    head_sha="" tag_sha="" peeled_sha="" partial_sha="" partial_peeled_sha=""
    while IFS=$'\t' read -r line_sha line_ref; do
      [[ -n "$line_sha" ]] || continue
      if [[ -n "$expected_peeled" && "$line_ref" == "$expected_peeled" ]]; then
        peeled_sha="$line_sha"
      elif [[ -n "$expected_head" && "$line_ref" == "$expected_head" ]]; then
        head_sha="$line_sha"
      elif [[ -n "$expected_tag" && "$line_ref" == "$expected_tag" ]]; then
        tag_sha="$line_sha"
      elif [[ -n "$expected_partial_peeled" && "$line_ref" == "$expected_partial_peeled" ]]; then
        partial_peeled_sha="$line_sha"
      elif [[ -n "$expected_partial" && "$line_ref" == "$expected_partial" ]]; then
        partial_sha="$line_sha"
      fi
    done <<< "$out"
    tag_sha="${peeled_sha:-$tag_sha}"
    partial_sha="${partial_peeled_sha:-$partial_sha}"
    if [[ -n "$head_sha" && -n "$tag_sha" && "$head_sha" != "$tag_sha" ]]; then
      printf 'error: ref "%s" is ambiguous in %s (matches both a branch and a tag); use refs/heads/%s or refs/tags/%s\n' \
        "$ref" "$repo" "$ref" "$ref" >&2
      return 1
    fi
    sha="${tag_sha:-$head_sha}"
    if [[ -n "$sha" && -n "$partial_sha" && "$sha" != "$partial_sha" ]]; then
      printf 'error: ref "%s" is ambiguous in %s (matches both %s and refs/%s); use a full refs/ path\n' \
        "$ref" "$repo" "$ref" "$ref" >&2
      return 1
    fi
    sha="${sha:-$partial_sha}"
    [[ -n "$sha" ]] || { printf 'error: %s not found in %s\n' "$ref" "$repo" >&2; return 1; }
    printf '%s\n' "$sha"
  else
    tmp=$(mktemp -d) || return 1
    if ! git init -q "$tmp" \
      || ! git -C "$tmp" -c protocol.file.allow=never -c protocol.ext.allow=never fetch -q --depth=1 -- "$repo" "$ref" 2> /dev/null; then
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
  local repo="$1" version="$2" kind
  kind=$(classify_docs_version "$version") || return 1
  if [[ "$kind" == semver ]]; then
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
  local list="$1" kind="$2" entries entry entry_kind url ref subdir path sha src tmp
  local args=""
  entries=$(read_plugin_entries "$list") || return 1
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
        sha=$(resolve_git_ref "$url" "$ref") || return 1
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
  done <<< "$entries"
  printf '%s\n' "${args# }"
}

# Materializes a plugin git source at its resolved SHA into a throwaway
# folder and prints it: clone --branch cannot take a bare 40-hex SHA, so
# the one-commit fetch resolve_git_ref uses is repeated into a checkout
# that stays. The caller removes the folder once it has been packed.
materialize_git_source() {
  local url="$1" sha="$2" subdir="$3" tmp
  validate_git_url "$url" || return 1
  validate_git_ref "$sha" || return 1
  tmp=$(mktemp -d) || return 1
  git init -q "$tmp" || { rm -rf "$tmp"; return 1; }
  git -C "$tmp" -c protocol.file.allow=never -c protocol.ext.allow=never fetch -q --depth=1 -- "$url" "$sha" || {
    rm -rf "$tmp"
    printf 'error: could not fetch %s at %s\n' "$url" "$sha" >&2
    return 1
  }
  git -C "$tmp" checkout -q FETCH_HEAD || { rm -rf "$tmp"; return 1; }
  if [[ -n "$subdir" ]]; then
    confine_subdir "$tmp" "$subdir" || { rm -rf "$tmp"; return 1; }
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
  local src="$1" kind="$2" json name filename before after artifact
  if [[ "$kind" == frontend ]]; then
    json=$(docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -v "$src:/work/src" \
      -v "$PLUGINS_DIR:/work/plugins" \
      "$NODE_IMAGE" sh -c "cd /work/src && npm pack --pack-destination /work/plugins --json") || return 1
    name=$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$json")
    filename=$(sed -n 's/.*"filename"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<< "$json")
    [[ -n "$name" && -n "$filename" ]] || {
      printf 'error: npm pack wrote no package name or tarball filename for %s\n' "$src" >&2
      return 1
    }
    printf '%s@/plugins/%s\n' "$name" "$filename"
  else
    before=$(find "$PLUGINS_DIR" -maxdepth 1 -name '*.whl' -printf '%f\n' | LC_ALL=C sort)
    # pip's status lines go to stdout and would leak into the bake
    # argument string, so this pack stays silent and the wheel is named
    # from the file-list diff instead.
    docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp \
      -v "$src:/work/src" \
      -v "$PLUGINS_DIR:/work/plugins" \
      "$PYTHON_IMAGE" sh -c "cd /work/src && python -m pip wheel --no-deps -w /work/plugins ." > /dev/null || return 1
    after=$(find "$PLUGINS_DIR" -maxdepth 1 -name '*.whl' -printf '%f\n' | LC_ALL=C sort)
    artifact=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))
    [[ -n "$artifact" && "$(wc -l <<< "$artifact")" -eq 1 ]] || {
      printf 'error: pip wheel wrote no single wheel for %s\n' "$src" >&2
      return 1
    }
    printf '/plugins/%s\n' "$artifact"
  fi
}

# The build-only entry point: wipes .builder/plugins/ so no stale artifact
# leaks into the bake context, packs every git/local source of both lists
# into it, and re-exports the plugin lists as the bake arguments
# (/plugins/<file>, <name>@/plugins/<file>.tgz) the Docs Dockerfiles
# install. The image tag and the OCI labels keep the resolved references
# prepare_bake exported — hash and <url>@<sha>#<subdirectory> identify the
# content, the file paths only locate it inside this build.
pack_plugins() {
  rm -rf "$PLUGINS_DIR"
  mkdir -p "$PLUGINS_DIR"
  BACKEND_PLUGINS=$(pack_plugin_list '.plugins.backend' backend) || return 1
  FRONTEND_PLUGINS=$(pack_plugin_list '.plugins.frontend' frontend) || return 1
  export BACKEND_PLUGINS FRONTEND_PLUGINS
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
