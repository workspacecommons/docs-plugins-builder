# shellcheck shell=bash
# Pure helpers of ./builder: they read their arguments and the environment and
# never call docker, git or yq, so the bats suite exercises them directly.

# DOCS_VERSION is either a released semver (resolved from the git tag
# v<version>) or, until the plugin system ships, a full commit SHA; anything
# else is a mistake worth failing loudly on.
classify_docs_version() {
  local value="$1"
  if [[ "$value" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
    printf 'semver\n'
  elif [[ "$value" =~ ^[0-9a-f]{40}$ ]]; then
    printf 'sha\n'
  else
    printf 'error: DOCS_VERSION "%s" is neither a semver (x.y.z[-pre][+build]) nor a 40-character commit SHA\n' "$value" >&2
    return 1
  fi
}

# A plugin must pin exact content (==x.y.z, @x.y.z or a URL) or the image tag
# stops identifying it; refuse the whole list, naming the first offender.
validate_plugin_pins() {
  local list="$1" token
  local -a tokens
  read -r -a tokens <<< "$list"
  for token in ${tokens[@]+"${tokens[@]}"}; do
    if [[ "$token" == *"://"* ]] \
      || [[ "$token" =~ ^[^@[:space:]=/]+==[[:digit:]][^=[:space:]]*$ ]] \
      || [[ "$token" =~ ^@[^@[:space:]/]+/[^@[:space:]/]+@[[:digit:]][^@[:space:]]*$ ]] \
      || [[ "$token" =~ ^[^@[:space:]/]+@[[:digit:]][^@[:space:]]*$ ]]; then
      continue
    fi
    printf 'error: plugin "%s" is not pinned to an exact version\n' "$token" >&2
    return 1
  done
}

# Tells one plugin entry apart: a bare string is a published specifier, an
# object with a git key is a git source, one with a path key a local source;
# an object with both keys, or with neither, is refused and named; it reads
# the compact JSON yq emits per entry, so only two key-presence checks run
# here.
classify_plugin_entry() {
  local entry="$1" has_git=no has_path=no
  if [[ "$entry" != '{'* ]]; then
    printf 'published\n'
    return
  fi
  [[ "$entry" =~ \"git\"[[:space:]]*: ]] && has_git=yes
  [[ "$entry" =~ \"path\"[[:space:]]*: ]] && has_path=yes
  if [[ "$has_git" == yes && "$has_path" == yes ]]; then
    printf 'error: plugin entry %s carries both a git and a path key\n' "$entry" >&2
    return 1
  fi
  if [[ "$has_git" == yes ]]; then
    printf 'git\n'
    return
  fi
  if [[ "$has_path" == yes ]]; then
    printf 'local\n'
    return
  fi
  printf 'error: plugin entry %s is neither a pinned specifier nor a git or path map\n' "$entry" >&2
  return 1
}

# Portable SHA-256 helpers (Linux sha256sum, macOS shasum) so pure helpers
# behave identically on developer laptops and Linux CI runners.
sha256_hex() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum | cut -c1-64
  else
    shasum -a 256 | cut -c1-64
  fi
}

sha256_file() {
  sha256_hex < "$1"
}

sha256_files() {
  if command -v sha256sum > /dev/null 2>&1; then
    sha256sum -- "$@"
  else
    shasum -a 256 -- "$@"
  fi
}

# Accept only remote git URLs (https://, ssh://, scp-like user@host:path, or
# SSH alias host:path) and refuse control chars, leading dashes, remote helpers
# (::), and local/plain-http schemes before any git invocation.
validate_git_url() {
  local url="$1" scheme rest authority path userinfo hostport user hostpath
  if [[ -z "$url" || "$url" == -* ]] || [[ "$url" =~ [[:space:][:cntrl:]] ]]; then
    printf 'error: unsupported or unsafe git URL "%s" (expected https://, ssh://, or scp-style [user@]host:path)\n' "$url" >&2
    return 1
  fi
  if [[ "$url" == https://* || "$url" == ssh://* ]]; then
    scheme="${url%%://*}"
    rest="${url#*://}"
    if [[ "$rest" != */* ]]; then
      printf 'error: unsupported or unsafe git URL "%s" (missing repository path)\n' "$url" >&2
      return 1
    fi
    authority="${rest%%/*}"
    path="/${rest#*/}"
    if [[ -z "$authority" || "$path" == "/" ]]; then
      printf 'error: unsupported or unsafe git URL "%s" (expected https://, ssh://, or scp-style [user@]host:path)\n' "$url" >&2
      return 1
    fi
    if [[ "$authority" == *@* ]]; then
      userinfo="${authority%@*}"
      hostport="${authority##*@}"
      if [[ -z "$userinfo" ]] || [[ "$scheme" == ssh && "$userinfo" == -* ]]; then
        printf 'error: unsupported or unsafe git URL "%s" (invalid userinfo)\n' "$url" >&2
        return 1
      fi
    else
      hostport="$authority"
    fi
    if ! { [[ "$hostport" =~ ^\[[0-9A-Fa-f:]+\](:[0-9]+)?$ ]] \
      || [[ "$hostport" =~ ^[^/:[:space:]@-][^/:[:space:]@]*(:[0-9]+)?$ ]]; }; then
      printf 'error: unsupported or unsafe git URL "%s" (invalid host)\n' "$url" >&2
      return 1
    fi
    return 0
  fi
  if [[ "$url" == *"://"* || "$url" == *"::"* ]]; then
    printf 'error: unsupported or unsafe git URL "%s" (expected https://, ssh://, or scp-style [user@]host:path)\n' "$url" >&2
    return 1
  fi
  if [[ "$url" == *@* ]]; then
    user="${url%%@*}"
    hostpath="${url#*@}"
    if [[ "$user" =~ ^[^/:[:space:]@-][^/:[:space:]@]*$ ]] \
      && [[ "$hostpath" =~ ^[^/:[:space:]@-][^/:[:space:]@]*:[^:[:space:]][^[:space:]]*$ ]]; then
      return 0
    fi
  elif [[ "$url" =~ ^[^/:[:space:]@-][^/:[:space:]@]*:[^/:[:space:]][^[:space:]]*$ ]]; then
    case "${url%%:*}" in
      file|ext|fd|http|https|git|ssh) ;;
      *) return 0 ;;
    esac
  fi
  printf 'error: unsupported or unsafe git URL "%s" (expected https://, ssh://, or scp-style [user@]host:path)\n' "$url" >&2
  return 1
}

# BuildKit only recognizes https://, ssh://, and user@host:path as remote git
# contexts (not bare SSH aliases) and docs_org requires a non-empty org segment.
validate_docs_repository() {
  local url="$1"
  validate_git_url "$url" || return 1
  if [[ "$url" != https://* && "$url" != ssh://* && "$url" != *@*:* ]]; then
    printf 'error: docs.repository "%s" must use https://, ssh://, or user@host:org/repo for BuildKit\n' "$url" >&2
    return 1
  fi
  if [[ -z "$(docs_org "$url")" ]]; then
    printf 'error: docs.repository "%s" has no organization segment for OCI labels\n' "$url" >&2
    return 1
  fi
}

# Refuse flag-like refs, globs, revision expressions, and control/whitespace
# characters before passing a ref to git ls-remote or git fetch.
validate_git_ref() {
  local ref="$1"
  if [[ -z "$ref" || "$ref" == -* || "$ref" == *..* || "$ref" == *'@{'* ]] \
    || [[ "$ref" == *[*?\[\\~^:]* ]] \
    || [[ "$ref" =~ [[:space:][:cntrl:]] ]]; then
    printf 'error: unsafe git ref "%s"\n' "$ref" >&2
    return 1
  fi
}

# Confirm that a relative subdirectory exists under root and resolves (after
# following symlinks) within root itself, preserving any trailing newlines.
confine_subdir() {
  local root="$1" subdir="$2" root_real target_real
  if [[ "$subdir" == /* || "$subdir" == ".." || "$subdir" == ../* || "$subdir" == */.. || "$subdir" == */../* ]] \
    || [[ "$subdir" =~ [[:cntrl:]] ]]; then
    printf 'error: subdirectory "%s" must be a relative path inside the source root\n' "$subdir" >&2
    return 1
  fi
  [[ -d "$root" ]] || { printf 'error: source folder %s not found\n' "$root" >&2; return 1; }
  [[ -d "$root/$subdir" ]] || { printf 'error: subdirectory %s not found in %s\n' "$subdir" "$root" >&2; return 1; }
  root_real=$(cd -P "$root" && pwd -P && printf x) || return 1
  root_real=${root_real%$'\nx'}
  target_real=$(cd -P "$root/$subdir" && pwd -P && printf x) || return 1
  target_real=${target_real%$'\nx'}
  if [[ "$target_real" != "$root_real" && "$target_real" != "${root_real%/}"/* ]]; then
    printf 'error: subdirectory "%s" escapes source root %s\n' "$subdir" "$root" >&2
    return 1
  fi
}

# tag = <version>-<NAME>-<hash> ('+' becomes '_', a SHA becomes
# '<first 7 hex>'); <hash> is the first 8 hex of sha256(DOCS_SHA + both
# plugin lists), so a moved tag or an edited pin yields a new tag instead of
# silently reusing an existing one.
compute_tag() {
  local docs_version="$1" docs_sha="$2" name="$3" backend="$4" frontend="$5"
  local kind hash
  kind=$(classify_docs_version "$docs_version") || return
  hash=$(printf '%s%s%s' "$docs_sha" "$backend" "$frontend" | sha256_hex | cut -c1-8) || return 1
  if [[ "$kind" == semver ]]; then
    printf '%s-%s-%s\n' "${docs_version//+/_}" "$name" "$hash"
  else
    printf '%s-%s-%s\n' "${docs_sha:0:7}" "$name" "$hash"
  fi
}

# The host folder of a local plugin source: path and optional subdirectory
# resolved against the directory of builder.yaml (CONFIG_FILE) unless the path
# is absolute, refused if
# empty or missing. hash_local_plugin and the build-time packing share it,
# so the folder the tag hashes is the folder packed into the image.
local_plugin_path() {
  local path="$1" subdir="${2:-}" base root
  [[ -n "$path" ]] || { printf 'error: local plugin source has an empty path\n' >&2; return 1; }
  base=$(dirname "$CONFIG_FILE")
  [[ "$base" == /* ]] || base="$PWD/$base"
  if [[ "$path" == /* ]]; then root="$path"; else root="$base/$path"; fi
  if [[ ! -d "$root" ]]; then
    printf 'error: local plugin folder %s not found\n' "$root" >&2
    return 1
  fi
  if [[ -n "$subdir" ]]; then
    confine_subdir "$root" "$subdir" || return 1
    root="$root/$subdir"
  fi
  printf '%s\n' "$root"
}

# A local source's identity is a sha256 of its sorted file list (each
# file's bytes under its path, .git and node_modules pruned); stripping the
# root prefix keeps the digest about content, not about where the checkout
# lives, and it reads the filesystem directly so plan can hash without
# docker, git or a pack run.
hash_local_plugin() {
  local path="$1" subdir="${2:-}" root file esc digest
  local -a batch=()
  root=$(local_plugin_path "$path" "$subdir") || return 1
  (
    set -o pipefail
    cd "$root" || exit 1
    # Batch normal paths into sha256sum/shasum for speed; escape any path
    # holding a newline or backslash so BusyBox/GNU/macOS stay identical and
    # no filename can spoof a second entry.
    find . \( -name .git -o -name node_modules \) -prune -o -type f -print0 \
      | LC_ALL=C sort -z \
      | {
          while IFS= read -r -d '' file; do
            if [[ "$file" == *$'\n'* || "$file" == *$'\r'* || "$file" == *\\* ]]; then
              if (( ${#batch[@]} > 0 )); then
                sha256_files "${batch[@]}" || exit 1
                batch=()
              fi
              digest=$(sha256_file "$file") || exit 1
              esc=${file//\\/\\\\}
              esc=${esc//$'\n'/\\n}
              esc=${esc//$'\r'/\\r}
              printf '\\%s  %s\n' "$digest" "$esc"
            else
              batch+=("$file")
              if (( ${#batch[@]} >= 500 )); then
                sha256_files "${batch[@]}" || exit 1
                batch=()
              fi
            fi
          done
          if (( ${#batch[@]} > 0 )); then
            sha256_files "${batch[@]}" || exit 1
          fi
        } \
      | sha256_hex
  ) || return 1
}

# Tells a git ref apart: a 40-hex value is a commit SHA that only a fetch
# can vouch for; anything else is a branch, tag or abbreviation that
# `git ls-remote` can resolve.
classify_git_ref() {
  if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then printf 'sha\n'; else printf 'ref\n'; fi
}

# The full reference of one image, backend or frontend: NAME is part of the
# repository name, so each image set publishes to its own two repositories.
# NAME is read from builder.yaml by lib/sources.sh.
# shellcheck disable=SC2153
image_ref() {
  local side="$1" tag="$2"
  printf '%sdocs-%s-%s:%s\n' "${REGISTRY:+$REGISTRY/}" "$NAME" "$side" "$tag"
}

# The org that owns the Docs repository, i.e. the <org> in the com.<org>
# plugin-list label keys; accepts https://, ssh:// and scp-like git URLs.
docs_org() {
  local url="$1" rest
  rest=${url#*://}
  rest=${rest#*@}
  rest=${rest//:/\/}
  rest=${rest#*/}
  printf '%s\n' "${rest%%/*}"
}

# What to tell the user when a login or a push to the registry fails: the two
# ways to authenticate, so the message alone is enough to fix it.
registry_login_hint() {
  local registry="$1"
  printf 'error: could not log in or push to %s. If it is an authentication error, either:\n' "$registry"
  printf '  1. log in once by hand: docker login %s   (a token with the write:packages scope), or\n' "${registry%%/*}"
  printf '  2. export REGISTRY_USERNAME and REGISTRY_PASSWORD (the token) so ./builder push logs in itself.\n'
}
