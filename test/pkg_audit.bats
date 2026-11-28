#!/usr/bin/env bats

SCRIPT="$BATS_TEST_DIRNAME/../pkg_audit.sh"

@test "--version prints the version and exits 0" {
    run "$SCRIPT" --version
    [ "$status" -eq 0 ]
    [[ "$output" == *"Version: v"* ]]
}

@test "invalid format is rejected" {
    run "$SCRIPT" -f xml
    [ "$status" -eq 1 ]
    [[ "$output" == *"[ERROR] Invalid format"* ]]
}

@test "--help exits 0" {
    run "$SCRIPT" --help
    [ "$status" -eq 0 ]
}

@test "-h exits 0" {
    run "$SCRIPT" -h
    [ "$status" -eq 0 ]
}

@test "wrong option given" {
    run "$SCRIPT" -z
    [ "$status" -eq 1 ]
}

@test "running with no arguments fails" {
    run "$SCRIPT"
    [ "$status" -eq 1 ]
}
