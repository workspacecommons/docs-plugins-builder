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
  for token in "${tokens[@]}"; do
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
# object with a git key is a git source; any other object is refused and
# named. It reads the compact JSON yq emits per entry.
classify_plugin_entry() {
  local entry="$1"
  if [[ "$entry" != '{'* ]]; then
    printf 'published\n'
    return
  fi
  if [[ "$entry" =~ \"git\"[[:space:]]*: ]]; then
    printf 'git\n'
    return
  fi
  printf 'error: plugin entry %s is neither a pinned specifier nor a git map\n' "$entry" >&2
  return 1
}

# tag = <version>-<NAME>-<hash> ('+' becomes '_', a SHA becomes
# '<first 7 hex>'); <hash> is the first 8 hex of sha256(DOCS_SHA + both
# plugin lists), so a moved tag or an edited pin yields a new tag instead of
# silently reusing an existing one.
compute_tag() {
  local docs_version="$1" docs_sha="$2" name="$3" backend="$4" frontend="$5"
  local kind hash
  kind=$(classify_docs_version "$docs_version") || return
  hash=$(printf '%s%s%s' "$docs_sha" "$backend" "$frontend" | sha256sum | cut -c1-8)
  if [[ "$kind" == semver ]]; then
    printf '%s-%s-%s\n' "${docs_version//+/_}" "$name" "$hash"
  else
    printf '%s-%s-%s\n' "${docs_sha:0:7}" "$name" "$hash"
  fi
}

# Tells a git ref apart: a 40-hex value is a commit SHA that only a fetch
# can vouch for; anything else is a branch, tag or abbreviation that
# `git ls-remote` can resolve.
classify_git_ref() {
  if [[ "$1" =~ ^[0-9a-f]{40}$ ]]; then printf 'sha\n'; else printf 'ref\n'; fi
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
