#!/usr/bin/env bats
# ABOUTME: End-to-end tests for scripts/query-council.sh using mock providers
# ABOUTME: Exercises orchestration, JSON shape, error handling, debate, roles

load test_helper

SCRIPT="${SCRIPTS_DIR}/query-council.sh"

setup() {
    mkdir -p "$TEST_TMP_DIR" "$TEST_CACHE_DIR"
    setup_mock_providers
}

teardown() {
    rm -rf "$TEST_CACHE_DIR"/* "$MOCK_PROVIDERS_DIR" 2>/dev/null || true
}

# Run query-council, dropping the human status stream on stderr so $output is
# the pure JSON document the script writes to stdout.
run_council() {
    run bash -c "bash '$SCRIPT' \"\$@\" 2>/dev/null" _ "$@"
}

# --- output shape ----------------------------------------------------------

@test "query-council: emits valid JSON with metadata and round1" {
    make_mock_provider alpha "Alpha answer"
    run_council --no-cache "what should we build?"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e . >/dev/null            # valid JSON
    echo "$output" | jq -e '.metadata' >/dev/null
    echo "$output" | jq -e '.round1' >/dev/null
}

@test "query-council: round1 has one entry per provider with its response" {
    make_mock_provider alpha "Alpha answer"
    make_mock_provider beta "Beta answer"
    run_council --no-cache "question"
    [ "$status" -eq 0 ]
    assert_json_eq "$output" '.round1.alpha.status' "success"
    assert_json_eq "$output" '.round1.alpha.response' "Alpha answer"
    assert_json_eq "$output" '.round1.beta.status' "success"
    assert_json_eq "$output" '.round1.beta.response' "Beta answer"
}

@test "query-council: metadata reflects the prompt and non-debate mode" {
    make_mock_provider alpha "ok"
    run_council --no-cache "design the cache layer"
    assert_json_eq "$output" '.metadata.prompt' "design the cache layer"
    assert_json_eq "$output" '.metadata.debate_mode' "false"
    # Non-debate runs carry no round2.
    run bash -c "echo '$output' | jq -e '.round2'"
    [ "$status" -ne 0 ]
}

# --- error handling --------------------------------------------------------

@test "query-council: a failing provider is reported as an error in round1" {
    make_mock_provider alpha "good answer"
    make_mock_provider beta "kaboom" 1
    run_council --no-cache "question"
    [ "$status" -eq 0 ]                              # one bad provider != fatal
    assert_json_eq "$output" '.round1.alpha.status' "success"
    assert_json_eq "$output" '.round1.beta.status' "error"
    # The provider's stderr is surfaced as the error message.
    [[ "$(echo "$output" | jq -r '.round1.beta.error')" == *"kaboom"* ]]
}

# --- provider selection ----------------------------------------------------

@test "query-council: --providers limits the run to the named providers" {
    make_mock_provider alpha "A"
    make_mock_provider beta "B"
    run_council --no-cache --providers=alpha "question"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e '.round1.alpha' >/dev/null
    run bash -c "echo '$output' | jq -e '.round1.beta'"
    [ "$status" -ne 0 ]
}

# --- role injection --------------------------------------------------------

@test "query-council: a role is injected into the prompt the provider receives" {
    make_mock_provider alpha "ok"
    run_council --no-cache --providers=alpha --roles=security "review this"
    [ "$status" -eq 0 ]
    local seen
    seen=$(mock_provider_last_prompt alpha)
    [[ "$seen" == *"[ROLE:"* ]]
    [[ "$seen" == *"[USER QUESTION]"* ]]
    [[ "$seen" == *"review this"* ]]
    # Metadata records the role that was used.
    assert_json_eq "$output" '.metadata.roles_used[0]' "security"
}

# --- debate mode -----------------------------------------------------------

@test "query-council: --debate produces a round2 with rebuttals" {
    make_mock_provider alpha "Alpha round one"
    make_mock_provider beta "Beta round one"
    run_council --no-cache --debate "question"
    [ "$status" -eq 0 ]
    assert_json_eq "$output" '.metadata.debate_mode' "true"
    echo "$output" | jq -e '.round2' >/dev/null
    assert_json_eq "$output" '.round2.alpha.status' "success"
    assert_json_eq "$output" '.round2.beta.status' "success"
}

@test "query-council: debate round2 prompt includes round1 responses" {
    make_mock_provider alpha "ALPHA_UNIQUE_TOKEN"
    make_mock_provider beta "BETA_UNIQUE_TOKEN"
    run_council --no-cache --debate "question"
    [ "$status" -eq 0 ]
    # The last prompt each provider saw is the round-2 rebuttal prompt, which
    # quotes every provider's round-1 answer.
    local seen
    seen=$(mock_provider_last_prompt alpha)
    [[ "$seen" == *"ALPHA_UNIQUE_TOKEN"* ]]
    [[ "$seen" == *"BETA_UNIQUE_TOKEN"* ]]
}

# --- caching ---------------------------------------------------------------

@test "query-council: second identical query is served from cache" {
    make_mock_provider alpha "cached answer"
    # First run populates the cache (caching on by default).
    run bash -c "bash '$SCRIPT' --providers=alpha 'cache me' 2>/dev/null"
    [ "$status" -eq 0 ]
    assert_json_eq "$output" '.round1.alpha.cached' "false"
    # Second identical run should hit the cache.
    run bash -c "bash '$SCRIPT' --providers=alpha 'cache me' 2>/dev/null"
    [ "$status" -eq 0 ]
    assert_json_eq "$output" '.round1.alpha.cached' "true"
    assert_json_eq "$output" '.round1.alpha.response' "cached answer"
}
