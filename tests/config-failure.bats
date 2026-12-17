#!/usr/bin/env bats

# A failed configuration read must stop plan and smoke before any git ref
# lookup, buildx bake, or docker compose call.

setup() {
  cd "$(dirname "$BATS_TEST_DIRNAME")" || exit
  export CALLS="$BATS_TEST_TMPDIR/calls" FAIL_ON=''
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/docker" <<'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$CALLS"
[[ "$*" == *mikefarah/yq* ]] || exit 0
[[ -z "$FAIL_ON" || "$*" != *"$FAIL_ON"* ]] || exit 1
case "$*" in
  *.name*) echo lti ;;
  *.docs.repository*) echo https://github.com/org/docs.git ;;
  *.docs.version*) echo 4.2.0 ;;
  *.plugins.backend*) echo '{"git":"https://github.com/org/plugin.git","ref":"main"}' ;;
esac
EOF
  cat > "$BATS_TEST_TMPDIR/bin/git" <<'EOF'
#!/usr/bin/env bash
printf 'git %s\n' "$*" >> "$CALLS"
printf '1111111111111111111111111111111111111111\trefs/tags/v4.2.0\n'
printf '2222222222222222222222222222222222222222\trefs/heads/main\n'
EOF
  chmod +x "$BATS_TEST_TMPDIR"/bin/*
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

reached() { grep -E '^git |buildx bake|compose .* up ' "$CALLS"; }

@test "plan and smoke reach git, bake and Compose when every read succeeds" {
  run ./builder plan
  [ "$status" -eq 0 ]
  run ./builder smoke
  [ "$status" -eq 0 ]
  run reached
  [[ "$output" == *'git '*'buildx bake'*'compose '* ]]
}

@test "plan stops before git and bake when a builder.yaml read fails" {
  local field
  for field in .name .plugins.backend .apps; do
    FAIL_ON="$field"
    : > "$CALLS"
    run ./builder plan
    [ "$status" -ne 0 ]
    run reached
    [ -z "$output" ]
  done
}

@test "smoke stops before git and Compose when a builder.yaml read fails" {
  local field
  for field in .name .plugins.backend .apps; do
    FAIL_ON="$field"
    : > "$CALLS"
    run ./builder smoke
    [ "$status" -ne 0 ]
    run reached
    [ -z "$output" ]
  done
}
