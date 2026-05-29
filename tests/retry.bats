#!/usr/bin/env bats
# ABOUTME: Tests for scripts/lib/retry.sh
# ABOUTME: Validates retryable-status classification, timeout fast-fail, and backoff

load test_helper

RETRY="${LIB_DIR}/retry.sh"

# --- Mocks -----------------------------------------------------------------
#
# curl_with_retry shells out to `curl` and `sleep`. We shadow both with bash
# functions so the suite never touches the network or wall-clock time.
#
# The `curl` mock emits an HTTP status code per call from the MOCK_CURL_CODES
# sequence (last value repeats once exhausted), writes MOCK_CURL_BODY to the
# `-o` target, and returns the matching MOCK_CURL_EXITS code. Attempt index is
# tracked in a file so it survives the command-substitution subshell that
# curl_with_retry runs it in. The `sleep` mock records its argument instead of
# blocking, so we can assert the backoff schedule.

curl() {
    local outfile="" prev=""
    local arg
    for arg in "$@"; do
        [[ "$prev" == "-o" ]] && outfile="$arg"
        prev="$arg"
    done

    local n
    n=$(cat "$MOCK_STATE")
    local codes=($MOCK_CURL_CODES)
    local exits=(${MOCK_CURL_EXITS:-})
    local last=$(( ${#codes[@]} - 1 ))
    local code="${codes[$n]:-${codes[$last]}}"
    local ex="${exits[$n]:-0}"
    echo $(( n + 1 )) > "$MOCK_STATE"

    [[ -n "$outfile" ]] && printf '%s' "${MOCK_CURL_BODY:-OK}" > "$outfile"
    printf '%s' "$code"
    return "$ex"
}

sleep() {
    echo "$1" >> "$SLEEP_LOG"
}

setup() {
    MOCK_STATE="${BATS_TEST_TMPDIR}/curl_attempt"
    SLEEP_LOG="${BATS_TEST_TMPDIR}/sleep_log"
    echo 0 > "$MOCK_STATE"
    : > "$SLEEP_LOG"
    export MOCK_STATE SLEEP_LOG
    # Keep the backoff schedule small and predictable.
    export COUNCIL_RETRY_DELAY=1
    export COUNCIL_MAX_RETRIES=3
    export COUNCIL_TIMEOUT=300
    unset MOCK_CURL_CODES MOCK_CURL_EXITS MOCK_CURL_BODY DEBUG
}

# --- is_retryable_status ---------------------------------------------------

@test "retry: 429 is retryable" {
    source "$RETRY"
    run is_retryable_status 429
    [ "$status" -eq 0 ]
}

@test "retry: 500/502/503/504 are retryable" {
    source "$RETRY"
    for code in 500 502 503 504; do
        run is_retryable_status "$code"
        [ "$status" -eq 0 ]
    done
}

@test "retry: 200 is not retryable" {
    source "$RETRY"
    run is_retryable_status 200
    [ "$status" -eq 1 ]
}

@test "retry: 400/401/404 are not retryable" {
    source "$RETRY"
    for code in 400 401 404; do
        run is_retryable_status "$code"
        [ "$status" -eq 1 ]
    done
}

# --- is_timeout_error ------------------------------------------------------

@test "retry: curl exit 28 is a timeout" {
    source "$RETRY"
    run is_timeout_error 28
    [ "$status" -eq 0 ]
}

@test "retry: other curl exit codes are not timeouts" {
    source "$RETRY"
    for code in 0 7 56; do
        run is_timeout_error "$code"
        [ "$status" -eq 1 ]
    done
}

# --- curl_with_retry: happy path -------------------------------------------

@test "retry: succeeds on first 200 without sleeping" {
    source "$RETRY"
    export MOCK_CURL_CODES="200"
    export MOCK_CURL_BODY="hello body"
    run curl_with_retry https://example.test
    [ "$status" -eq 0 ]
    [ "$output" = "hello body" ]
    [ ! -s "$SLEEP_LOG" ]   # no retries => no sleeps
}

@test "retry: returns response body unchanged" {
    source "$RETRY"
    export MOCK_CURL_CODES="200"
    export MOCK_CURL_BODY='{"choices":[{"text":"ok"}]}'
    run curl_with_retry https://example.test
    [ "$status" -eq 0 ]
    [ "$output" = '{"choices":[{"text":"ok"}]}' ]
}

# --- curl_with_retry: retry behavior ---------------------------------------

@test "retry: retries on 503 then succeeds, with exponential backoff" {
    source "$RETRY"
    export MOCK_CURL_CODES="503 503 200"
    export MOCK_CURL_BODY="recovered"
    run curl_with_retry https://example.test
    [ "$status" -eq 0 ]
    [ "$output" = "recovered" ]
    # Two retries: delays 1s then 2s (doubling).
    run cat "$SLEEP_LOG"
    [ "${lines[0]}" = "1" ]
    [ "${lines[1]}" = "2" ]
    [ "${#lines[@]}" -eq 2 ]
}

@test "retry: retries on 429 (rate limit) then succeeds" {
    source "$RETRY"
    export MOCK_CURL_CODES="429 200"
    export MOCK_CURL_BODY="ok-after-throttle"
    run curl_with_retry https://example.test
    [ "$status" -eq 0 ]
    [ "$output" = "ok-after-throttle" ]
    run wc -l < "$SLEEP_LOG"
    [ "$output" -eq 1 ]
}

@test "retry: exhausts retries on persistent 503 (backoff 1,2,4)" {
    source "$RETRY"
    export MOCK_CURL_CODES="503"   # always 503
    export MOCK_CURL_BODY="still failing"
    run curl_with_retry https://example.test
    # Note: current implementation returns 0 even after exhausting retries;
    # this test documents that contract so a future change is a conscious one.
    [ "$status" -eq 0 ]
    [ "$output" = "still failing" ]
    run cat "$SLEEP_LOG"
    [ "${lines[0]}" = "1" ]
    [ "${lines[1]}" = "2" ]
    [ "${lines[2]}" = "4" ]
    [ "${#lines[@]}" -eq 3 ]   # MAX_RETRIES sleeps
}

@test "retry: does not retry a non-retryable 400" {
    source "$RETRY"
    export MOCK_CURL_CODES="400"
    export MOCK_CURL_BODY='{"error":"bad request"}'
    run curl_with_retry https://example.test
    [ "$status" -eq 0 ]
    [ "$output" = '{"error":"bad request"}' ]
    [ ! -s "$SLEEP_LOG" ]   # no retry on 4xx
}

# --- curl_with_retry: network errors ---------------------------------------

@test "retry: retries on transient curl network error then succeeds" {
    source "$RETRY"
    export MOCK_CURL_CODES="000 000 200"
    export MOCK_CURL_EXITS="7 7 0"   # 7 = couldn't connect
    export MOCK_CURL_BODY="connected"
    run curl_with_retry https://example.test
    [ "$status" -eq 0 ]
    [ "$output" = "connected" ]
    run wc -l < "$SLEEP_LOG"
    [ "$output" -eq 2 ]
}

@test "retry: returns curl exit code after exhausting network-error retries" {
    source "$RETRY"
    export MOCK_CURL_CODES="000"
    export MOCK_CURL_EXITS="7 7 7 7"
    export MOCK_CURL_BODY="never connected"
    run curl_with_retry https://example.test
    [ "$status" -eq 7 ]
}

# --- curl_with_retry: timeout fast-fail ------------------------------------

@test "retry: timeout (exit 28) fails fast without retrying" {
    source "$RETRY"
    export MOCK_CURL_CODES="000"
    export MOCK_CURL_EXITS="28"
    run curl_with_retry https://example.test
    [ "$status" -eq 28 ]
    [ ! -s "$SLEEP_LOG" ]   # no retries on timeout
}

@test "retry: timeout emits a JSON error envelope mentioning the timeout" {
    source "$RETRY"
    export MOCK_CURL_CODES="000"
    export MOCK_CURL_EXITS="28"
    export COUNCIL_TIMEOUT=42
    run curl_with_retry https://example.test
    [ "$status" -eq 28 ]
    echo "$output" | jq -e '.error.message' >/dev/null
    [[ "$output" == *"42 seconds"* ]]
}

# --- configuration ---------------------------------------------------------

@test "retry: honors COUNCIL_MAX_RETRIES=0 (no retries)" {
    export COUNCIL_MAX_RETRIES=0
    source "$RETRY"
    export MOCK_CURL_CODES="503"
    export MOCK_CURL_BODY="one shot"
    run curl_with_retry https://example.test
    [ "$status" -eq 0 ]
    [ "$output" = "one shot" ]
    [ ! -s "$SLEEP_LOG" ]
}
