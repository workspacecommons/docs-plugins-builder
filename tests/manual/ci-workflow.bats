#!/usr/bin/env bats

# Like renovate.bats, these tests need a Docker daemon with network access
# (to pull the linting images), so they live outside the non-recursive
# `docker run --rm -v "$PWD:/code" bats/bats:1.11.1 tests` invocation. Run
# directly on a host with Docker, e.g. `bats tests/manual/ci-workflow.bats`.

ACTIONLINT_IMAGE="rhysd/actionlint:1.7.7"
SHELLCHECK_IMAGE="koalaman/shellcheck:v0.11.0"
YQ_IMAGE="mikefarah/yq:4.44.3"

setup() {
  cd "$(dirname "$(dirname "$BATS_TEST_DIRNAME")")" || exit
}

@test "ci.yml is a schema-valid, semantically correct GitHub Actions workflow" {
  run docker run --rm -v "$PWD:/repo" -w /repo "$ACTIONLINT_IMAGE" .github/workflows/ci.yml
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the shellcheck step's command actually passes against the current builder script" {
  run docker run --rm -v "$PWD:/mnt" "$SHELLCHECK_IMAGE" -x builder
  [ "$status" -eq 0 ]
}

@test "ci.yml contains no secrets context reference or hardcoded credential-like value" {
  run grep -inE 'secret|password|token|api[_-]?key' .github/workflows/ci.yml
  [ "$status" -eq 1 ]
}
