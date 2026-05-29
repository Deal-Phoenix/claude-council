# ABOUTME: Common test utilities and setup for bats tests
# ABOUTME: Sourced by all test files to provide shared fixtures and helpers

# Project root directory
export PROJECT_ROOT="${BATS_TEST_DIRNAME}/.."
export SCRIPTS_DIR="${PROJECT_ROOT}/scripts"
export LIB_DIR="${SCRIPTS_DIR}/lib"
export CONFIG_DIR="${PROJECT_ROOT}/config"

# Test-specific directories
export TEST_TMP_DIR="${BATS_TEST_TMPDIR:-/tmp/council-tests}"
export TEST_CACHE_DIR="${TEST_TMP_DIR}/cache"
export TEST_FIXTURES_DIR="${BATS_TEST_DIRNAME}/fixtures"

# Override cache dir for tests
export COUNCIL_CACHE_DIR="$TEST_CACHE_DIR"
export COUNCIL_CACHE_TTL=3600

# Tests should never spawn the streaming tmux pane — it spawns a real
# split that waits for keypress, leaving orphans that accumulate across
# bats runs. NO_PANE skips opening; AUTO_CLOSE is a belt-and-suspenders
# fallback if any code path bypasses NO_PANE in the future.
export COUNCIL_NO_PANE=1
export COUNCIL_AUTO_CLOSE=1

# Setup - runs before each test
setup() {
    mkdir -p "$TEST_TMP_DIR"
    mkdir -p "$TEST_CACHE_DIR"
}

# Teardown - runs after each test
teardown() {
    rm -rf "$TEST_CACHE_DIR"/*
}

# Helper: check if command exists
command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Helper: compute a PATH that excludes the directories holding codex and gemini.
# Use when a test needs to assert "no providers available" on a developer machine
# that has the CLI agents installed.
path_without_clis() {
    local clean=$PATH
    local cli dir
    for cli in codex gemini; do
        dir=$(dirname "$(command -v "$cli" 2>/dev/null)" 2>/dev/null || true)
        [[ -n "$dir" ]] || continue
        clean=$(echo "$clean" | tr ':' '\n' | grep -vF -- "$dir" | tr '\n' ':')
    done
    echo "${clean%:}"
}

# Helper: assert JSON field equals value
# Usage: assert_json_eq "$json" ".field" "expected"
assert_json_eq() {
    local json="$1"
    local path="$2"
    local expected="$3"
    local actual
    actual=$(echo "$json" | jq -r "$path")
    if [[ "$actual" != "$expected" ]]; then
        echo "JSON assertion failed: $path"
        echo "  Expected: $expected"
        echo "  Actual: $actual"
        return 1
    fi
}

# Helper: assert JSON field exists
assert_json_has() {
    local json="$1"
    local path="$2"
    if ! echo "$json" | jq -e "$path" >/dev/null 2>&1; then
        echo "JSON field missing: $path"
        return 1
    fi
}

# Helper: create mock provider response
mock_provider_response() {
    local status="${1:-success}"
    local response="${2:-Test response}"
    local cached="${3:-false}"
    jq -n --arg s "$status" --arg r "$response" --argjson c "$cached" \
        '{status: $s, response: $r, cached: $c}'
}

# ---------------------------------------------------------------------------
# Mock provider fixture
#
# query-council.sh discovers and invokes providers out of PROVIDERS_DIR. These
# helpers stand up an isolated PROVIDERS_DIR full of fake provider scripts so
# the orchestrator can be tested end-to-end without API keys, real binaries, or
# network access. Discovery gates unknown providers on <NAME>_API_KEY, so each
# mock registers its own key automatically.
#
# Usage:
#   setup_mock_providers
#   make_mock_provider alpha "Alpha says hi"        # succeeds
#   make_mock_provider beta  "boom" 1               # fails (exit 1, msg on stderr)
#   run bash "$SCRIPTS_DIR/query-council.sh" --no-cache "question"
# ---------------------------------------------------------------------------

# Create an isolated providers dir and point query-council.sh at it.
# Clears any inherited real API keys so only mock providers are discovered.
setup_mock_providers() {
    export MOCK_PROVIDERS_DIR="${TEST_TMP_DIR}/providers"
    rm -rf "$MOCK_PROVIDERS_DIR"
    mkdir -p "$MOCK_PROVIDERS_DIR"
    export PROVIDERS_DIR="$MOCK_PROVIDERS_DIR"
    # Don't let the developer's real environment leak real providers in.
    unset GEMINI_API_KEY OPENAI_API_KEY GROK_API_KEY XAI_API_KEY PERPLEXITY_API_KEY
}

# Write a discoverable mock provider script.
# Usage: make_mock_provider <name> [response] [exit_code]
#   response   : text the provider emits (default "Response from <name>")
#   exit_code  : non-zero makes the provider fail (writes response to stderr,
#                exits with that code) to exercise the error branch.
# Each invocation also records the exact prompt it received to
# "<dir>/<name>.last_prompt", so tests can assert role/debate prompt injection.
make_mock_provider() {
    local name="$1"
    local response="${2:-Response from ${name}}"
    local exit_code="${3:-0}"
    local script="${MOCK_PROVIDERS_DIR}/${name}.sh"

    {
        echo '#!/bin/bash'
        echo "# Mock provider for tests. Prompt is \$1."
        echo "printf '%s' \"\$1\" > \"${MOCK_PROVIDERS_DIR}/${name}.last_prompt\""
        if [[ "$exit_code" -ne 0 ]]; then
            printf 'printf %%s %q >&2\n' "$response"
            echo "exit ${exit_code}"
        else
            printf 'printf %%s %q\n' "$response"
        fi
    } > "$script"
    chmod +x "$script"

    # Make discoverable via the <NAME>_API_KEY gate in discover_providers.
    local key_var
    key_var="$(echo "$name" | tr '[:lower:]' '[:upper:]')_API_KEY"
    export "$key_var=test-key"
}

# Return the prompt a given mock provider last received.
mock_provider_last_prompt() {
    cat "${MOCK_PROVIDERS_DIR}/${1}.last_prompt"
}
