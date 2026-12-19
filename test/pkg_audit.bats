#!/usr/bin/env bats

SCRIPT="$BATS_TEST_DIRNAME/../pkg_audit.sh"

setup() {
    PATH="$BATS_TEST_DIRNAME/bin:$PATH"
}

@test "--version prints the version and exits 0" {
    run "$SCRIPT" --version
    [ "$status" -eq 0 ]
    [[ "$output" == *"Version: v"* ]]
}

@test "invalid format is rejected" {
    run "$SCRIPT" -f xml
    [ "$status" -eq 2 ]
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
    [ "$status" -eq 2 ]
}

@test "running with no arguments fails" {
    run "$SCRIPT"
    [ "$status" -eq 2 ]
}

@test "identical nodes exit 0" {
    run "$SCRIPT" -b node01 -t node01 -o "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
}

@test "drift exits 1" {
    run "$SCRIPT" -b node01 -t node02 -o "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
}

@test "unreachable node exits 2 and saves no report" {
    run "$SCRIPT" -b node01 -t node99 -o "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 2 ]
    [[ "$output" != *"Report saved"* ]]
}

@test "256 missing packages is still drift" {
    run "$SCRIPT" -b bigbase -t bigtarget -o "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" != *"matches baseline"* ]]
}

@test "verbose shows the report even when nodes match" {
    run "$SCRIPT" -v -b node01 -t node01 -o "$BATS_TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Package Audit Report"* ]]
}
