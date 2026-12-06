#!/usr/bin/env bats

# Unlike builder.bats, these tests need a Docker daemon and network access
# (to run the real Renovate tooling), so they live in a subdirectory the
# non-recursive `docker run --rm -v "$PWD:/code" bats/bats:1.11.1 tests`
# invocation never scans. Run them directly on a host with Docker, e.g.
# `bats tests/manual/renovate.bats`.

RENOVATE_IMAGE="renovate/renovate:39.264.0"

setup() {
  cd "$(dirname "$(dirname "$BATS_TEST_DIRNAME")")" || exit
}

# Runs Renovate's own local extraction against a builder.yaml fixture and
# prints the extracted deps, so tests can assert on real tool output
# instead of re-implementing the regexes.
extract() {
  docker run --rm -v "$1:/usr/src/app" -w /usr/src/app \
    -e LOG_LEVEL=info -e RENOVATE_PLATFORM=local -e RENOVATE_CONFIG_FILE=renovate.json \
    --entrypoint renovate "$RENOVATE_IMAGE" --dry-run=extract
}

@test "renovate.json validates against the Renovate schema and its regex managers parse" {
  run docker run --rm -v "$PWD:/usr/src/app" -w /usr/src/app \
    --entrypoint renovate-config-validator "$RENOVATE_IMAGE" renovate.json
  [ "$status" -eq 0 ]
  [[ "$output" == *'Config validated successfully'* ]]
}

@test "the three managers extract docs.version, the backend pin and the frontend pin from builder.yaml, and only from builder.yaml" {
  run extract "$PWD"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"depName": "docs"'*'"packageName": "https://github.com/workspacecommons/docs"'*'"currentValue": "add4014204415bf85172fc469154f12e556c0abe"'*'"datasource": "git-tags"'* ]]
  [[ "$output" == *'"depName": "docs-plugin-lti"'*'"currentValue": "0.1.0"'*'"datasource": "pypi"'* ]]
  [[ "$output" == *'"depName": "@workspacecommons/docs-plugin-lti"'*'"currentValue": "0.1.0"'*'"datasource": "npm"'* ]]
  # Scoped to the three custom regex managers, not Renovate's output as a
  # whole: the default github-actions manager legitimately also extracts
  # from .github/workflows/ci.yml once that file exists, which is wanted,
  # not a leak of the regex managers.
  local regex_section files
  regex_section=$(sed -n '/"regex": \[/,/^       \]/p' <<< "$output")
  files=$(grep -o '"packageFile": "[^"]*"' <<< "$regex_section" | sort -u)
  [ "$files" == '"packageFile": "builder.yaml"' ]
}

@test "an unpinned or URL-pinned backend plugin is left for a human, not swept into a bump PR" {
  local fixture="$BATS_TEST_TMPDIR"
  cp renovate.json "$fixture/"
  cat > "$fixture/builder.yaml" <<'EOF'
name: lti
docs:
  repository: https://github.com/workspacecommons/docs.git
  version: add4014204415bf85172fc469154f12e556c0abe
plugins:
  backend:
    - docs-plugin-lti==0.1.0
    - docs-plugin-unpinned
    - https://example.com/docs-plugin-url.tar.gz
  frontend:
    - "@workspacecommons/docs-plugin-lti@0.1.0"
apps: [lti]
registry:
EOF
  run extract "$fixture"
  [ "$status" -eq 0 ]
  [[ "$output" != *'docs-plugin-unpinned'* ]]
  [[ "$output" != *'docs-plugin-url'* ]]
  [[ "$output" == *'"depName": "docs-plugin-lti"'* ]]
}
