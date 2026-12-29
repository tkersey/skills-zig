#!/usr/bin/env bash
set -euo pipefail
trap 'printf "seq CLI smoke failed at line %s\n" "$LINENO" >&2' ERR

binary=$1
unset CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID PI_SESSION_ID PI_SESSION_FILE
unset PI_CODING_AGENT_SESSION_DIR PI_CODING_AGENT_DIR
unset ANTIGRAVITY_CONVERSATION_ID ANTIGRAVITY_APP_DATA_DIR ANTIGRAVITY_AGENT
unset CODEX_HOME CLAUDE_CONFIG_DIR
temp_base=$(cd "${TMPDIR:-/tmp}" && pwd -P)
cache_dir=$(mktemp -d "$temp_base/seq-v1-smoke.XXXXXX")
trap 'test -n "${cache_dir:-}" && rm -rf -- "$cache_dir"' EXIT
export HOME="$cache_dir/home" SEQ_CACHE_DIR="$cache_dir/cache"
mkdir -p "$HOME"
bash scripts/test-seq-observation-contract.sh "$binary"
message_definition=apps/seq/src/v1/fixtures/message-observation.json
external_definition=apps/seq/src/v1/fixtures/external-observation.json
external_facts=apps/seq/src/v1/fixtures/external-facts.json
ranked_definition=apps/seq/src/v1/fixtures/ranked-observation.json
ranked_facts=apps/seq/src/v1/fixtures/ranked-facts.json
rollout=apps/seq/src/v1/fixtures/rollout.jsonl
opencode_history=apps/seq/src/v1/fixtures/opencode/prompt-history.jsonl
pi_session=apps/seq/src/v1/fixtures/pi/session.jsonl
nested_outputs=libs/trace_core/testdata/nested_tool_outputs.jsonl
fixture_root="$cache_dir/fixture-root"
cp -R apps/seq/src/v1/fixtures "$fixture_root"
rm -rf -- "$fixture_root/claude" "$fixture_root/antigravity"

check_output=$("$binary" definition check \
  --definition "$message_definition" \
  --format json)
grep -Fq '"schema":"seq-definition-check-result/v1"' <<<"$check_output"
grep -Fq '"valid":true' <<<"$check_output"
grep -Fq '"cache_hit":false' <<<"$check_output"
grep -Fq '"authority_granted":false' <<<"$check_output"

warm_check_output=$("$binary" definition check \
  --definition "$message_definition" \
  --format json)
grep -Fq '"valid":true' <<<"$warm_check_output"
grep -Fq '"cache_hit":true' <<<"$warm_check_output"

plan_file=$(find \
  "$SEQ_CACHE_DIR/definitions/plans" \
  -type f \
  -print \
  -quit)
test -n "$plan_file"
printf '%s\n' 'corrupt-cache-entry' >"$plan_file"
rebuilt_check_output=$("$binary" definition check \
  --definition "$message_definition" \
  --format json)
grep -Fq '"valid":true' <<<"$rebuilt_check_output"
grep -Fq '"cache_hit":false' <<<"$rebuilt_check_output"

observation_output=$("$binary" observe \
  --definition "$message_definition" \
  --projection rows \
  --path "$rollout" \
  --param needle=failure \
  --format json)
grep -Fq '"schema":"seq-observation-result/v2"' <<<"$observation_output"
grep -Fq '"schema":"example-message-rows/v1"' <<<"$observation_output"
grep -Fq '"text":"Observed FAILURE evidence"' <<<"$observation_output"
grep -Fq '"source_event_id":"sha256:' <<<"$observation_output"
grep -Fq '"physical_passes":1' <<<"$observation_output"
grep -Fq '"files_opened":1' <<<"$observation_output"
grep -Fq '"rows_materialized":0' <<<"$observation_output"
grep -Fq '"authority_granted":false' <<<"$observation_output"

stdin_observation_output=$("$binary" observe \
  --definition "$external_definition" \
  --input facts=- \
  --projection rows \
  --format json \
  <"$external_facts")
grep -Fq '"files_opened":0' <<<"$stdin_observation_output"
grep -Fq '"files":0' <<<"$stdin_observation_output"

opencode_output=$("$binary" observe \
  --definition "$message_definition" \
  --projection rows \
  --path "$opencode_history" \
  --param needle=verifier \
  --format json)
grep -Fq '"adapter":"opencode-prompt-history-jsonl/v1"' <<<"$opencode_output"
grep -Fq '"session_id":"opencode-session:' <<<"$opencode_output"
grep -Fq '"text":"run the verifier"' <<<"$opencode_output"
grep -Fq '"physical_passes":1' <<<"$opencode_output"
grep -Fq '"files_opened":1' <<<"$opencode_output"

opencode_sessions=$("$binary" sessions \
  --root apps/seq/src/v1/fixtures/opencode \
  --format json)
opencode_session_id=$(jq -er '.[0].session_id' <<<"$opencode_sessions")
[[ "$opencode_session_id" == opencode-session:* ]]
grep -Fq '"originator":"opencode"' <<<"$opencode_sessions"

opencode_turns=$("$binary" turns \
  --path "$opencode_history" \
  --format json)
grep -Fq "\"session_id\":\"$opencode_session_id\"" <<<"$opencode_turns"
grep -Fq '"user_message":"run the verifier"' <<<"$opencode_turns"

opencode_tools=$("$binary" tool-lifecycle \
  --path "$opencode_history" \
  --format json)
grep -Fq "\"session_id\":\"$opencode_session_id\"" <<<"$opencode_tools"
grep -Fq '"lifecycle_status":"completed"' <<<"$opencode_tools"
grep -Fq '"output_text":"ok"' <<<"$opencode_tools"
opencode_results=$("$binary" query --path "$opencode_history" --spec '{"dataset":"tool_results"}')
jq -e 'length == 1 and (.[0] | .source_adapter == "opencode-prompt-history-jsonl/v1" and
  has("touched_paths_json") and has("file_op") and .has_failed_output_part == false)' \
  <<<"$opencode_results" >/dev/null

opencode_query=$("$binary" query \
  --path "$opencode_history" \
  --spec '{"dataset":"turns","select":["session_id","turn_index","user_message"],"limit":5,"format":"json"}')
grep -Fq '"user_message":"inspect the adapter"' <<<"$opencode_query"
if opencode_structured_error=$("$binary" query \
  --path "$opencode_history" \
  --spec '{"dataset":"structured_values","select":["document_id"],"limit":5,"format":"json"}' \
  2>&1)
then
  exit 1
fi
grep -Fq '"code":"OpenCodeStructuredValuesUnavailable"' \
  <<<"$opencode_structured_error"

pi_sessions=$("$binary" sessions --root apps/seq/src/v1/fixtures/pi --format json)
jq -e 'length == 1 and (.[0] | .session_id == "pi-fixture" and
  .originator == "pi" and .cwd == "/pi-fixture-repo" and .turn_count == 2 and
  .thread_name == "Pi branch fixture" and .total_tokens == 80 and
  .input_tokens == 65 and .cached_input_tokens == 2 and .output_tokens == 15 and
  .parent_session_id == null and .has_non_linear_branches == true)' <<<"$pi_sessions" >/dev/null

pi_turns=$("$binary" turns --path "$pi_session" --format json)
jq -e '(sort_by(.turn_index) | map(.is_active_branch)) == [true, false] and
  (any(.[]; .turn_index == 1 and .final_answer == "Alternative Pi FAILURE answer")) and
  (any(.[]; .turn_index == 2 and .final_answer == "Second Pi answer"))' \
  <<<"$pi_turns" >/dev/null
if grep -Fq 'PRIVATE_PI_REASONING' <<<"$pi_turns"; then
  exit 1
fi

pi_observation=$("$binary" observe \
  --definition "$message_definition" --projection rows \
  --path "$pi_session" --param needle=failure --format json)
grep -Fq '"adapter":"pi-session-jsonl/v1"' <<<"$pi_observation"
grep -Fq '"text":"inspect Pi FAILURE evidence"' <<<"$pi_observation"
grep -Fq '"text":"Alternative Pi FAILURE answer"' <<<"$pi_observation"
grep -Fq '"source_event_id":"sha256:' <<<"$pi_observation"

pi_graph_definition=apps/seq/src/v1/fixtures/pi/graph-observation.json
mkdir -p "$cache_dir/codex/sessions"
cp "$rollout" "$cache_dir/codex/sessions/rollout.jsonl"
pi_graph=$(CODEX_HOME="$cache_dir/codex" "$binary" observe \
  --definition "$pi_graph_definition" --projection rows --path "$pi_session" --format json)
jq -e '.corpus.adapter == "pi-session-jsonl/v1" and .corpus.files == 1 and
  .data.rows[0].session_id == "pi-fixture"' <<<"$pi_graph" >/dev/null
pi_graph_root=$("$binary" observe --definition "$pi_graph_definition" --projection rows \
  --root apps/seq/src/v1/fixtures/pi --format json)
jq -e '.corpus.files == 1 and (.data.rows | length == 1) and
  .data.rows[0].session_id == "pi-fixture"' <<<"$pi_graph_root" >/dev/null

pi_messages=$("$binary" query --path "$pi_session" \
  --spec '{"dataset":"messages","select":["text"],"limit":100,"format":"json"}')
grep -Fq 'Original Pi answer' <<<"$pi_messages"
grep -Fq 'Alternative Pi FAILURE answer' <<<"$pi_messages"
if grep -Fq 'PRIVATE_PI_REASONING' <<<"$pi_messages"; then
  exit 1
fi

pi_payloads=$("$binary" query --path "$pi_session" \
  --spec '{"dataset":"source_events","select":["source_event_id","payload_json","format"],"limit":100,"format":"json"}')
jq -e 'any(.[]; .payload_json.id == "a4" and .payload_json.parentId == "u1" and
  .format == "pi_session_jsonl")' <<<"$pi_payloads" >/dev/null
if grep -Eq 'PRIVATE_PI_REASONING|PRIVATE_PI_TOOL_SIGNATURE' <<<"$pi_payloads"; then
  exit 1
fi
pi_raw=$("$binary" query --path "$pi_session" \
  --spec '{"dataset":"source_events","select":["source_event_id","raw_json"],"limit":100,"format":"json"}')
grep -Fq 'PRIVATE_PI_REASONING' <<<"$pi_raw"
grep -Fq 'PRIVATE_PI_TOOL_SIGNATURE' <<<"$pi_raw"
test "$(jq -c 'map(.source_event_id)' <<<"$pi_payloads")" = \
  "$(jq -c 'map(.source_event_id)' <<<"$pi_raw")"

pi_tools=$("$binary" tool-lifecycle --path "$pi_session" --format json)
jq -e 'length == 1 and (.[0] | .tool_name == "bash" and .turn_index == 1 and
  .lifecycle_status == "completed" and .output_text == "{\"status\":\"ok\"}")' \
  <<<"$pi_tools" >/dev/null
pi_structured=$("$binary" query --path "$pi_session" \
  --spec '{"dataset":"structured_values","select":["json_pointer","scalar_value"],"limit":10,"format":"json"}')
jq -e 'any(.[]; .json_pointer == "/status" and .scalar_value == "ok")' \
  <<<"$pi_structured" >/dev/null
test "$("$binary" session-graph --path "$pi_session" --format json)" = '[]'

pi_tail=$(CODEX_THREAD_ID= PI_SESSION_ID= PI_SESSION_FILE="$PWD/$pi_session" \
  "$binary" tail --current --once --format json)
grep -Fq '"format":"pi_session_jsonl"' <<<"$pi_tail"
pi_excluded=$(PI_SESSION_FILE="$pi_session" "$binary" turns --path "$pi_session" \
  --exclude-current --format json)
test "$pi_excluded" = '[]'
pi_find=$("$binary" find-session --root apps/seq/src/v1/fixtures/pi \
  --session-id pi-fixture --format json)
grep -Fq '"session_id":"pi-fixture"' <<<"$pi_find"

if pi_usage_error=$("$binary" query --path "$pi_session" \
  --spec '{"dataset":"token_events","select":["total_tokens"],"format":"json"}' 2>&1)
then
  exit 1
fi
grep -Fq '"code":"PiCumulativeTokenEventsUnavailable"' <<<"$pi_usage_error"

codex_usage="$cache_dir/codex-usage.jsonl"
cat >"$codex_usage" <<'JSONL'
{"type":"session_meta","timestamp":"2026-11-28T00:00:00Z","payload":{"id":"thread-a","session_id":"root-a"}}
{"type":"event_msg","timestamp":"2026-11-28T00:00:01Z","payload":{"type":"task_started","turn_id":"turn-1"}}
{"type":"event_msg","ordinal":2,"timestamp":"2026-11-28T00:00:02Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12},"last_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}}
{"type":"token_usage_record","ordinal":3,"timestamp":"2026-11-28T00:00:03Z","payload":{"thread_id":"thread-a","turn_id":"turn-1","session_id":"root-a","response_id":"resp-1","usage":{"input_tokens":40,"cached_input_tokens":30,"cache_write_input_tokens":5,"output_tokens":7,"reasoning_output_tokens":3,"total_tokens":47}}}
{"type":"event_msg","ordinal":4,"timestamp":"2026-11-28T00:00:04Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":50,"cached_input_tokens":30,"output_tokens":9,"reasoning_output_tokens":3,"total_tokens":59},"last_token_usage":{"input_tokens":40,"cached_input_tokens":30,"output_tokens":7,"reasoning_output_tokens":3,"total_tokens":47}}}}
JSONL
codex_tokens=$("$binary" query --path "$codex_usage" \
  --spec '{"dataset":"token_events","select":["usage_model","request_key","request_record","usage_finality","quantity_state","total_tokens","cache_creation_input_tokens","total_total_tokens"],"format":"json"}')
jq -e 'length == 2 and .[0].usage_model == null and .[0].total_total_tokens == 12 and
  .[1] == {"usage_model":"per-request","request_key":"thread-a:resp-1",
    "request_record":"here","usage_finality":"final","quantity_state":"usable",
    "total_tokens":47,"cache_creation_input_tokens":5,"total_total_tokens":null}' \
  <<<"$codex_tokens" >/dev/null

claude_fixtures=apps/seq/src/v1/fixtures/claude
"$binary" capabilities --format json |
  jq -e '.source_adapters | any(.[]; . == "claude-code-transcript-jsonl/v1")' >/dev/null
claude_outcomes="$cache_dir/turn-outcomes.jsonl"
cp "$claude_fixtures/turn-outcomes.jsonl" "$claude_outcomes"
touch -t 202001010000 "$claude_outcomes"
claude_turns=$("$binary" turns --path "$claude_outcomes" --format json)
jq -e 'map(.status_reason) == ["claude_end_turn", "claude_tool_ended_turn",
  "claude_interrupted", "claude_text_end", "claude_superseded", "stale_ongoing_file"]' \
  <<<"$claude_turns" >/dev/null
jq -e 'map(.origin) == ["human", "sdk", "human", "human", "human", "human"]' \
  <<<"$claude_turns" >/dev/null
claude_tokens=$("$binary" query --path "$claude_fixtures/request-records.jsonl" \
  --spec '{"dataset":"token_events","select":["request_key","request_record","usage_model","usage_finality","quantity_state","has_total_usage","total_tokens"],"format":"json"}')
jq -e 'length == 2 and all(.[]; .request_record == "here" and .usage_model == "per-request" and
  .usage_finality == "final" and .quantity_state == "usable" and .has_total_usage == false)' \
  <<<"$claude_tokens" >/dev/null
claude_observation=$("$binary" observe --definition "$message_definition" --projection rows \
  --path "$claude_fixtures/turn-outcomes.jsonl" --param needle=a --format json)
grep -Fq '"adapter":"claude-code-transcript-jsonl/v1"' <<<"$claude_observation"
if claude_conflict=$("$binary" sessions --source claude-code --root "$claude_fixtures" \
  --format json); then
  exit 1
fi
jq -e '.code == "ConflictingSourceSelectors"' <<<"$claude_conflict" >/dev/null
claude_config="$cache_dir/claude-config"
claude_project="$claude_config/projects/-repo"
claude_current_id=b1000000-0000-4000-8000-000000000001
mkdir -p "$claude_project"
cp "$claude_fixtures/fork-parent/$claude_current_id.jsonl" "$claude_project/"
claude_default=$(CLAUDE_CONFIG_DIR="$claude_config" "$binary" sessions --source claude-code \
  --format json)
jq -e --arg id "$claude_current_id" 'length == 1 and .[0].session_id == $id' \
  <<<"$claude_default" >/dev/null
claude_tail=$(CLAUDE_CONFIG_DIR="$claude_config" CLAUDE_CODE_SESSION_ID="$claude_current_id" \
  "$binary" tail --current --once --limit 1 --format json)
grep -Fq '"format":"claude_code_jsonl"' <<<"$claude_tail"
if claude_ambiguous=$(CLAUDE_CONFIG_DIR="$claude_config" CODEX_THREAD_ID=codex-hint \
  CLAUDE_CODE_SESSION_ID="$claude_current_id" "$binary" tail --current --once --format json); then
  exit 1
fi
jq -e '.code == "AmbiguousCurrentSessionSource"' <<<"$claude_ambiguous" >/dev/null
claude_selected=$(CLAUDE_CONFIG_DIR="$claude_config" CODEX_THREAD_ID=codex-hint \
  CLAUDE_CODE_SESSION_ID="$claude_current_id" "$binary" tail --current --once --source claude-code \
  --limit 1 --format json)
grep -Fq "\"session_id\":\"$claude_current_id\"" <<<"$claude_selected"
if claude_missing=$(CLAUDE_CONFIG_DIR="$claude_config" CODEX_THREAD_ID=codex-hint \
  "$binary" tail --current --once --source claude-code --format json); then
  exit 1
fi
jq -e '.code == "CurrentSessionUnavailable"' <<<"$claude_missing" >/dev/null
if claude_explain=$("$binary" explain --definition "$message_definition" --projection rows \
  --source claude-code --format json); then
  exit 1
fi
jq -e '.code == "ExplainDoesNotReadCorpus"' <<<"$claude_explain" >/dev/null
if claude_undeclared=$("$binary" observe --definition "$message_definition" --projection rows \
  --source claude-code --param needle=a --format json); then
  exit 1
fi
jq -e '.code == "ObservationSelectorNotDeclared"' <<<"$claude_undeclared" >/dev/null

claude_definitions=$claude_fixtures/observations
claude_family="$cache_dir/claude-outside"
claude_root_id=d0000000-0000-4000-8000-000000000001
claude_worker_id=$claude_root_id/agent-a1b2c3d4e5f600001
mkdir -p "$claude_family" "$cache_dir/home" "$cache_dir/pi"
cp -R "$claude_fixtures/worker/proj" "$claude_family/proj"
claude_root_path="$claude_family/proj/$claude_root_id.jsonl"
claude_isolated() {
  HOME="$cache_dir/home" CODEX_HOME="$cache_dir/codex" CLAUDE_CONFIG_DIR="$claude_config" \
    PI_CODING_AGENT_DIR="$cache_dir/pi" PI_CODING_AGENT_SESSION_DIR="$cache_dir/pi" \
    "$binary" "$@"
}
claude_lineage=$(claude_isolated observe --definition "$claude_definitions/family-lineage.json" \
  --projection rows --path "$claude_root_path" --format json)
jq -e --arg root "$claude_root_id" --arg worker "$claude_worker_id" '
  .corpus.files == 2 and .corpus.sessions == 2 and
  (.data.rows | map(.session_id) | sort) == [$root, $worker] and
  .stats.discovery_files_opened > 0 and .limitations == []' <<<"$claude_lineage" >/dev/null
claude_reachable=$(claude_isolated observe --definition "$pi_graph_definition" \
  --projection rows --path "$claude_root_path" --format json)
jq -e --arg root "$claude_root_id" '.corpus.files == 2 and .corpus.sessions == 2 and
  (.data.rows | map(.session_id)) == [$root]' <<<"$claude_reachable" >/dev/null
claude_root_bytes=$(wc -c <"$claude_root_path")
claude_joined=$(claude_isolated observe --definition "$claude_definitions/session-self-join.json" \
  --projection rows --path "$claude_root_path" --format json)
jq -e --arg root "$claude_root_id" --argjson bytes "$claude_root_bytes" '
  .corpus.files == 1 and .corpus.sessions == 1 and .data.rows == [{"session_id": $root}] and
  .stats.files_opened == 1 and .stats.discovery_files_opened == 0 and
  .stats.discovery_bytes_read == 0 and .stats.corpus_bytes_read == $bytes' \
  <<<"$claude_joined" >/dev/null

claude_window=$claude_fixtures/time-window/projects
claude_late_id=e0000000-0000-4000-8000-000000000002
claude_present=$(claude_isolated observe --definition "$claude_definitions/session-self-join.json" \
  --projection rows --root "$claude_window" --session-id "$claude_late_id" --format json)
jq -e --arg id "$claude_late_id" '.data.rows == [{"session_id": $id}]' \
  <<<"$claude_present" >/dev/null
if claude_pruned=$(claude_isolated observe \
  --definition "$claude_definitions/session-self-join.json" --projection rows \
  --root "$claude_window" --session-id "$claude_late_id" --until 2026-11-01T00:00:00Z \
  --format json); then
  exit 1
fi
jq -e '.code == "SessionNotFound"' <<<"$claude_pruned" >/dev/null
claude_native_late=$(claude_isolated turns --root "$claude_window" \
  --session-id "$claude_late_id" --until 2026-11-01T00:00:00Z --format json)
test "$claude_native_late" = '[]'
if claude_native_absent=$(claude_isolated turns --root "$claude_window" \
  --session-id e0000000-0000-4000-8000-0000000000ff --until 2026-11-01T00:00:00Z \
  --format json); then
  exit 1
fi
jq -e '.code == "SessionNotFound"' <<<"$claude_native_absent" >/dev/null

claude_excluded=$(claude_isolated observe --definition "$claude_definitions/session-exclusion.json" \
  --projection rows --root "$claude_family" --param "exclude_session_id=$claude_root_id" \
  --format json)
jq -e --arg worker "$claude_worker_id" '
  .data.rows == [{"session_id": $worker, "lineage_conflict": false}] and
  (.limitations | all(startswith("claude_worker_parent_missing") | not))' \
  <<<"$claude_excluded" >/dev/null
claude_worker_only=$(claude_isolated observe \
  --definition "$claude_definitions/session-exclusion.json" --projection rows \
  --root "$claude_family" --session-id "$claude_worker_id" --param exclude_session_id=none \
  --format json)
jq -e --arg worker "$claude_worker_id" '
  .data.rows == [{"session_id": $worker, "lineage_conflict": false}] and
  (.limitations | all(startswith("claude_worker_parent_missing") | not))' \
  <<<"$claude_worker_only" >/dev/null
claude_orphan_root="$cache_dir/claude-orphan"
claude_orphan_id=d0000000-0000-4000-8000-000000000005
cp -R "$claude_fixtures/worker-missing-parent" "$claude_orphan_root"
jq '.selectors += ["session-id"]' "$claude_definitions/family-lineage.json" \
  >"$cache_dir/family-lineage-selected.json"
claude_orphan=$(claude_isolated observe --definition "$cache_dir/family-lineage-selected.json" \
  --projection rows --root "$claude_orphan_root" --session-id "$claude_orphan_id" --format json)
jq -e '.corpus.files == 1 and (.limitations | index("claude_worker_parent_missing: 1") != null)' \
  <<<"$claude_orphan" >/dev/null
claude_conflict_root="$cache_dir/claude-identity-conflict"
cp -R "$claude_fixtures/worker-identity-conflict" "$claude_conflict_root"
jq '.selectors += ["session-id"] | .requires.operators += ["filter"] |
  .relations[0].fields += ["lineage_conflict"] |
  .pipeline = [.pipeline[0],
    {"op": "filter", "input": "session_rows", "as": "clean",
      "where": [{"field": "lineage_conflict", "op": "eq", "value": false}]},
    (.pipeline[1] | .inputs = ["clean", "clean", "clean"])]' \
  "$claude_definitions/family-lineage.json" >"$cache_dir/lineage-filter.json"
claude_restaged=$(claude_isolated observe --definition "$cache_dir/lineage-filter.json" \
  --projection rows --root "$claude_conflict_root" \
  --session-id d0000000-0000-4000-8000-000000000006 --format json)
jq -e '(.data.rows | map(.session_id)) == ["d0000000-0000-4000-8000-000000000006"] and
  .corpus.parser_warning_count > 0' <<<"$claude_restaged" >/dev/null
claude_truncated_root="$cache_dir/claude-truncated"
mkdir -p "$claude_truncated_root/proj"
cp "$claude_fixtures/worker/proj/$claude_root_id.jsonl" "$claude_truncated_root/proj/"
printf '{"type":"user","uuid":"u1","sessi' \
  >"$claude_truncated_root/proj/e0000000-0000-4000-8000-000000000002.jsonl"
claude_truncated=$(claude_isolated observe \
  --definition "$claude_definitions/session-exclusion.json" --projection rows \
  --root "$claude_truncated_root" --param exclude_session_id=none --format json)
jq -e '.corpus.adapter == "claude-code-transcript-jsonl/v1" and
  .corpus.parser_warning_count == 1' <<<"$claude_truncated" >/dev/null
pi_malformed_root="$cache_dir/pi-malformed"
mkdir -p "$pi_malformed_root"
cp "$pi_session" "$pi_malformed_root/"
printf '{not json\n' >"$pi_malformed_root/z.jsonl"
jq '.relations[0].fields = ["session_id"] | .pipeline[2].fields = ["session_id"] |
  .projections.rows.fields = ["session_id"]' "$claude_definitions/session-exclusion.json" \
  >"$cache_dir/session-ids.json"
if pi_mixed=$(claude_isolated observe --definition "$cache_dir/session-ids.json" \
  --projection rows --root "$pi_malformed_root" --param exclude_session_id=none --format json); then
  exit 1
fi
jq -e '.code == "MixedPhysicalSourceAdapters"' <<<"$pi_mixed" >/dev/null
claude_workflow="$cache_dir/claude-workflow"
claude_workflow_id=d0000000-0000-4000-8000-000000000010
claude_workflow_worker=$claude_workflow_id/workflows/wf_0001/agent-c1c2c3c4c5c600002
# The same worker resumed after its run continues in a direct transcript.
claude_resumed_worker=$claude_workflow_id/agent-c1c2c3c4c5c600002
claude_workflow_run="$claude_workflow/projects/-work-flow/$claude_workflow_id/subagents/workflows"
cp -R "$claude_fixtures/workflow" "$claude_workflow"
claude_workflow_env() {
  HOME="$cache_dir/home" CODEX_HOME="$cache_dir/codex" CLAUDE_CONFIG_DIR="$claude_workflow" \
    "$binary" "$@"
}
for claude_workflow_selection in "--source=claude-code" "--root=$claude_workflow/projects"; do
  claude_workflow_selector=("${claude_workflow_selection%%=*}" "${claude_workflow_selection#*=}")
  claude_workflow_sessions=$(claude_workflow_env sessions "${claude_workflow_selector[@]}" \
    --format json)
  jq -e --arg worker "$claude_workflow_worker" --arg resumed "$claude_resumed_worker" '
    length == 4 and (map(.session_id) | unique | length == 4) and
    any(.[]; .session_id == $worker) and any(.[]; .session_id == $resumed) and
    all(.[]; .path | endswith("/journal.jsonl") | not)' \
    <<<"$claude_workflow_sessions" >/dev/null
  for claude_workflow_definition in session-exclusion session-self-join family-lineage; do
    claude_workflow_args=(--definition "$claude_definitions/$claude_workflow_definition.json")
    if [[ $claude_workflow_definition == session-exclusion ]]; then
      claude_workflow_args+=(--param exclude_session_id=none)
    fi
    claude_workflow_observed=$(claude_workflow_env observe "${claude_workflow_args[@]}" \
      --projection rows "${claude_workflow_selector[@]}" --format json)
    jq -e --arg worker "$claude_workflow_worker" --arg resumed "$claude_resumed_worker" '
      .corpus.files == 4 and (.data.rows | any(.[]; .session_id == $worker)) and
      (.data.rows | any(.[]; .session_id == $resumed)) and
      (.limitations | index("claude_workflow_journals_excluded: 1") != null)' \
      <<<"$claude_workflow_observed" >/dev/null
  done
done
if claude_journal_path=$(claude_workflow_env turns \
  --path "$claude_workflow_run/wf_0001/journal.jsonl" --format json); then
  exit 1
fi
jq -e '.code == "UnclassifiedSessionFormat"' <<<"$claude_journal_path" >/dev/null
printf '{"type":"paused"}\n' >"$claude_workflow/projects/-work-flow/stray.jsonl"
if claude_stray=$(claude_workflow_env observe \
  --definition "$claude_definitions/session-self-join.json" --projection rows \
  --root "$claude_workflow/projects" --format json); then
  exit 1
fi
jq -e '.code == "UnclassifiedSessionFormat"' <<<"$claude_stray" >/dev/null

twin_home="$cache_dir/codex-twin"
twin_live="$twin_home/sessions"
twin_archive="$twin_home/archived_sessions"
twin_dir="brain/a0000000-0000-4000-8000-000000000002/.system_generated/logs"
twin_files=apps/seq/src/v1/fixtures/claude/twin/codex
mkdir -p "$twin_live"
cp "$twin_files/root.jsonl" "$twin_live/elsewhere.jsonl"
for folder in "$twin_live" "$twin_archive"; do
  mkdir -p "$folder/$twin_dir"
  twin_path="$folder/$twin_dir/transcript_full.jsonl"
  cp "$twin_files/worker.jsonl" "$twin_path"
  twin_graph=$(CODEX_HOME="$twin_home" "$binary" observe --path "$twin_path" \
    --definition apps/seq/src/v1/fixtures/lineage-observation.json --projection rows --format json)
  jq -e --arg live "$twin_live" --arg archive "$twin_archive" '
    .selection.root == $live and .selection.archive_root == $archive and
    .corpus.sessions == 2 and
    ([.data.rows[].session_id] | sort) == ["7f000000-0000-4000-8000-000000000001", "twin-worker"]' \
    <<<"$twin_graph" >/dev/null
  rm -f -- "$twin_path"
done

agy_fixtures=apps/seq/src/v1/fixtures/antigravity
agy_app="$cache_dir/agy-app"
agy_root_id=a0000000-0000-4000-8000-000000000001
agy_worker_id=a0000000-0000-4000-8000-000000000002
agy_sub_id=a0000000-0000-4000-8000-000000000003
cp -R "$agy_fixtures" "$agy_app"
rm -f -- "$agy_app/compressed.jsonl.zst"
mkdir -p "$agy_app/brain/$agy_root_id/.system_generated/logs/chunks" \
  "$agy_app/brain/$agy_root_id/scratch" "$agy_app/conversations"
cp "$agy_app/brain/$agy_root_id/.system_generated/logs/transcript_full.jsonl" \
  "$agy_app/brain/$agy_root_id/.system_generated/logs/transcript.jsonl"
printf '{}\n' >"$agy_app/brain/$agy_root_id/.system_generated/logs/chunks/chunk-0.jsonl"
printf '{}\n' >"$agy_app/brain/$agy_root_id/scratch/scratch.jsonl"
printf '{"step":1,"note":"experiment"}\n' >"$agy_app/brain/$agy_root_id/experiment-log.jsonl"
printf '{}\n' >"$agy_app/history.jsonl"
agy_env() {
  HOME="$cache_dir/home" CODEX_HOME="$cache_dir/codex" ANTIGRAVITY_APP_DATA_DIR="$agy_app" \
    "$binary" "$@"
}
"$binary" capabilities --format json |
  jq -e '.source_adapters | any(.[]; . == "antigravity-transcript-jsonl/v1")' >/dev/null
agy_sessions=$(agy_env sessions --source antigravity --format json)
jq -e --arg root "$agy_root_id" --arg worker "$agy_worker_id" --arg sub "$agy_sub_id" '
  length == 3 and
  (map(.session_id) | sort) == [$root, $worker, $sub] and
  all(.[]; .originator == "antigravity" and .cwd == "/Users/tk/work dir/repo") and
  (map(select(.session_id == $root))[0].thread_name == "Audit \"seq\" adapter") and
  (map(select(.session_id == $root))[0].spawned_worker_count == 1) and
  (map(select(.session_id == $worker))[0].spawned_worker_count == 1)' \
  <<<"$agy_sessions" >/dev/null
agy_peer=$(agy_env find-session --source antigravity --prompt 'Check leaf.' --format json)
test "$agy_peer" = '[]'
agy_human=$(agy_env find-session --source antigravity --prompt 'Inspect FAILURE' --format json)
jq -e --arg root "$agy_root_id" 'map(.session_id) == [$root]' <<<"$agy_human" >/dev/null
agy_root_path="$agy_app/brain/$agy_root_id/.system_generated/logs/transcript_full.jsonl"
touch -t 202501010000 "$agy_root_path"
agy_restored=$(agy_env sessions --source antigravity --since 2026-11-10T10:00:00Z --format json)
jq -e --arg root "$agy_root_id" 'any(.[]; .session_id == $root)' <<<"$agy_restored" >/dev/null
agy_late=$(agy_env query --source antigravity --since 2026-11-10T10:00:04Z \
  --spec '{"dataset":"source_events","select":["session_id","native_id"],"format":"json"}')
jq -e --arg root "$agy_root_id" \
  'map(select(.session_id == $root) | .native_id) == ["step-4","step-5"]' <<<"$agy_late" >/dev/null
agy_worker_path="$agy_app/brain/$agy_worker_id/.system_generated/logs/transcript_full.jsonl"
agy_explicit=$(agy_env session-detail --root "$agy_app/brain" --path "$agy_worker_path" --format json)
jq -e --arg root "$agy_root_id" '.session.control_parent_session_id == $root and
  .session.root_session_id == $root and .session.lineage_conflict == false' <<<"$agy_explicit" >/dev/null
agy_msgs=$(agy_env query --path "$agy_root_path" \
  --spec '{"dataset":"messages","select":["role","text"],"limit":20,"format":"json"}')
grep -Fq 'Root FAILURE answer complete.' <<<"$agy_msgs"
if grep -Fq 'SECRET_THINKING' <<<"$agy_msgs"; then exit 1; fi
agy_payloads=$(agy_env query --path "$agy_root_path" \
  --spec '{"dataset":"source_events","select":["native_id","payload_json","format"],"limit":20,"format":"json"}')
jq -e 'all(.[]; .format == "antigravity_transcript_jsonl")' <<<"$agy_payloads" >/dev/null
if grep -Fq 'SECRET_THINKING' <<<"$agy_payloads"; then exit 1; fi
agy_raw=$(agy_env query --path "$agy_root_path" \
  --spec '{"dataset":"source_events","select":["raw_json"],"limit":20,"format":"json"}')
grep -Fq 'SECRET_THINKING' <<<"$agy_raw"
for fmt in json jsonl; do
  agy_default=$(agy_env query --path "$agy_root_path" \
    --spec '{"dataset":"source_events","limit":20,"format":"'"$fmt"'"}')
  jq -se 'flatten | length == 6 and all(.[]; has("raw_json") and .raw_json == null)' \
    <<<"$agy_default" >/dev/null
  if grep -Fq 'SECRET_THINKING' <<<"$agy_default"; then exit 1; fi
done
agy_hidden=$(agy_env query --path "$agy_root_path" \
  --spec '{"dataset":"source_events","select":["native_id"],"where":[{"field":"raw_json","op":"contains","value":"SECRET_THINKING"}],"format":"json"}')
jq -e 'length == 0' <<<"$agy_hidden" >/dev/null
agy_structured=$(agy_env query --path "$agy_root_path" \
  --spec '{"dataset":"structured_values","select":["json_pointer","scalar_value"],"limit":20,"format":"json"}')
jq -e 'any(.[]; .json_pointer == "/status" and .scalar_value == "ok") and
  any(.[]; .json_pointer == "/count" and .scalar_value == "3")' <<<"$agy_structured" >/dev/null
agy_tokens=$(agy_env query --path "$agy_root_path" \
  --spec '{"dataset":"token_events","select":["usage_model","request_key","request_record","usage_finality","quantity_state","input_tokens","cached_input_tokens","output_tokens","total_tokens","cache_creation_input_tokens","reasoning_output_tokens"],"format":"json"}')
jq -e 'length == 3 and all(.[]; .usage_model == "per-request" and .request_record == "here" and
  .usage_finality == "final" and .quantity_state == "usable" and
  .cache_creation_input_tokens == null and .reasoning_output_tokens == null) and
  .[0].input_tokens == 50 and .[0].cached_input_tokens == 40 and .[0].total_tokens == 55 and
  .[1].input_tokens == 15 and .[1].cached_input_tokens == 5 and .[1].total_tokens == 18 and
  .[2].input_tokens == 100 and .[2].cached_input_tokens == 80 and .[2].total_tokens == 115' \
  <<<"$agy_tokens" >/dev/null
agy_tail=$(ANTIGRAVITY_CONVERSATION_ID="$agy_root_id" agy_env tail --current --once \
  --limit 2 --format json)
jq -e 'length == 2 and .[0].native_id == "step-4" and .[1].native_id == "step-5"' \
  <<<"$agy_tail" >/dev/null
agy_all=$(agy_env tail --path "$agy_root_path" --once --limit 20 --format json)
jq -e 'length == 6 and all(.[]; .raw_json == null)' <<<"$agy_all" >/dev/null
if grep -Fq 'SECRET_THINKING' <<<"$agy_all"; then exit 1; fi
if agy_ambig=$(CODEX_THREAD_ID=codex-1 ANTIGRAVITY_CONVERSATION_ID="$agy_root_id" \
  agy_env tail --current --once --format json); then
  exit 1
fi
jq -e '.code == "AmbiguousCurrentSessionSource"' <<<"$agy_ambig" >/dev/null
agy_disambig=$(CODEX_THREAD_ID=codex-1 ANTIGRAVITY_CONVERSATION_ID="$agy_root_id" \
  agy_env tail --current --once --source antigravity --limit 1 --format json)
jq -e 'length == 1 and .[0].native_id == "step-5"' <<<"$agy_disambig" >/dev/null
agy_dot=$(agy_env session-graph --source antigravity --format dot)
grep -Fq 'digraph antigravity_sessions {' <<<"$agy_dot"
test "$(grep -c ' -> ' <<<"$agy_dot")" = 2
agy_lineage=$(agy_env observe --definition "$claude_definitions/family-lineage.json" \
  --projection rows --path "$agy_root_path" --format json)
jq -e --arg root "$agy_root_id" --arg worker "$agy_worker_id" --arg sub "$agy_sub_id" \
  --arg brain "$agy_app/brain" '
  .corpus.adapter == "antigravity-transcript-jsonl/v1" and
  .corpus.files == 3 and .corpus.sessions == 3 and
  .selection.root == $brain and .selection.archive_root == null and
  (.data.rows | map(.session_id) | sort) == [$root, $worker, $sub] and
  .limitations == []' <<<"$agy_lineage" >/dev/null
agy_lineage_nohome=$(env -u HOME -u CODEX_HOME -u ANTIGRAVITY_APP_DATA_DIR \
  SEQ_CACHE_DIR="$cache_dir/nohome-cache" \
  "$binary" observe --definition "$claude_definitions/family-lineage.json" \
  --projection rows --path "$agy_root_path" --format json)
jq -e --arg brain "$agy_app/brain" \
  --arg sd "$(jq -r '.selection_digest' <<<"$agy_lineage")" '
  .selection.root == $brain and .selection.archive_root == null and
  .selection_digest == $sd and .corpus.sessions == 3' <<<"$agy_lineage_nohome" >/dev/null

agy_nocwd_id=a0000000-0000-4000-8000-000000000099
mkdir -p "$agy_app/brain/$agy_nocwd_id/.system_generated/logs"
printf '%s\n%s\n' \
  '{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-11-10T11:00:00Z","content":"<USER_REQUEST>Solo root</USER_REQUEST>"}' \
  '{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-10T11:00:01Z","model":"gemini-3-pro","content":"Solo answer"}' \
  >"$agy_app/brain/$agy_nocwd_id/.system_generated/logs/transcript_full.jsonl"
jq '.selectors += ["repo"]' "$claude_definitions/session-exclusion.json" \
  >"$cache_dir/agy-repo-exclusion.json"
agy_repo_obs=$(agy_env observe --definition "$cache_dir/agy-repo-exclusion.json" \
  --projection rows --source antigravity --repo "/Users/tk/work dir/repo" \
  --param exclude_session_id=none --format json)
jq -e '.corpus.sessions == 3 and
  (.limitations | index("antigravity_root_cwd_unavailable: 1") != null)' \
  <<<"$agy_repo_obs" >/dev/null

agy_db="$agy_app/conversation_summaries.db"
printf '%0100d' 0 >"$agy_db"
printf 'incomplete' >"$agy_db-wal"
agy_db_obs=$(agy_env observe --definition "$cache_dir/agy-repo-exclusion.json" \
  --projection rows --source antigravity --repo "/Users/tk/work dir/repo" \
  --param exclude_session_id=none --format json)
jq -se '
  .[1].stats.discovery_files_opened == (.[0].stats.discovery_files_opened + 2) and
  .[1].stats.discovery_bytes_read == (.[0].stats.discovery_bytes_read + 100) and
  .[1].stats.corpus_bytes_read == .[0].stats.corpus_bytes_read and
  (.[1].limitations | index("antigravity_summary_db_unavailable: 4") != null)' \
  <<<"$agy_repo_obs$agy_db_obs" >/dev/null
test ! -e "$agy_db-shm"
test "$(cat "$agy_db-wal")" = incomplete
test "$(cat "$agy_db")" = "$(printf '%0100d' 0)"
rm -f -- "$agy_db" "$agy_db-wal"
for n in {1..64}; do
  printf 'artifact' >"$agy_app/brain/$agy_nocwd_id/$n.md"
done
agy_partial=$(agy_env observe --definition "$cache_dir/agy-repo-exclusion.json" \
  --projection rows --source antigravity --repo "/Users/tk/work dir/repo" \
  --param exclude_session_id=none --format json)
jq -e '.corpus.sessions == 3 and
  (.limitations | index("antigravity_artifacts_incomplete: 1") != null)' \
  <<<"$agy_partial" >/dev/null

agy_corrupt_id=a0000000-0000-4000-8000-000000000098
mkdir -p "$agy_app/brain/$agy_corrupt_id/.system_generated/logs"
printf '{not-valid-json\n' \
  >"$agy_app/brain/$agy_corrupt_id/.system_generated/logs/transcript_full.jsonl"
agy_corrupt_obs=$(agy_env observe --definition "$claude_definitions/session-exclusion.json" \
  --projection rows --source antigravity --param exclude_session_id=none --format json)
jq -e '.corpus.adapter == "antigravity-transcript-jsonl/v1" and
  .corpus.sessions == 5 and .corpus.parser_warning_count == 1' <<<"$agy_corrupt_obs" >/dev/null
rm -rf -- "$agy_app/brain/$agy_corrupt_id"

sym_base="$cache_dir/sym-def-test"
mkdir -p "$sym_base/real/skills/pkg/definitions/seq" "$sym_base/home/.agents" "$sym_base/home/.claude" \
  "$sym_base/real/cache-target"
printf '{"schema":"definition-manifest/v1","entries":["seq/obs.json"]}\n' \
  >"$sym_base/real/skills/pkg/definitions/manifest.json"
cp "$message_definition" "$sym_base/real/skills/pkg/definitions/seq/obs.json"
ln -s "$sym_base/real/skills" "$sym_base/home/.agents/skills"
ln -s "$sym_base/home/.agents/skills" "$sym_base/home/.claude/skills"
ln -s "$sym_base/real/cache-target" "$sym_base/cache-link"
ln -s "$sym_base/real/skills/pkg/definitions/seq/obs.json" "$sym_base/leaf-link.json"
sym_cold=$(HOME="$sym_base/home" SEQ_CACHE_DIR="$sym_base/cache-link/sub" "$binary" definition check \
  --definition "$sym_base/home/.agents/skills/pkg/definitions/seq/obs.json" --format json)
jq -e '.valid == true and .compile_stats.cache_hit == false' <<<"$sym_cold" >/dev/null
sym_warm=$(HOME="$sym_base/home" SEQ_CACHE_DIR="$sym_base/cache-link/sub" "$binary" definition check \
  --definition "$sym_base/home/.claude/skills/pkg/definitions/seq/obs.json" --format json)
jq -e --arg d "$(jq -r '.definition.digest' <<<"$sym_cold")" '
  .valid == true and .compile_stats.cache_hit == true and .definition.digest == $d' \
  <<<"$sym_warm" >/dev/null
if sym_leaf=$(HOME="$sym_base/home" "$binary" definition check \
  --definition "$sym_base/leaf-link.json" --format json); then
  exit 1
fi
jq -e '.valid == false and .errors[0].code == "SymlinkDefinitionPath"' <<<"$sym_leaf" >/dev/null

external_output=$("$binary" observe \
  --definition "$external_definition" \
  --projection rows \
  --input "facts=$external_facts" \
  --format json)
grep -Fq '"adapter":"immutable-relation-json/v1"' <<<"$external_output"
grep -Fq '"rows":[{"id":"second"}]' <<<"$external_output"
grep -Fq '"authority_granted":false' <<<"$external_output"

ranked_output=$("$binary" observe \
  --definition "$ranked_definition" \
  --projection rows \
  --input "facts=$ranked_facts" \
  --format json)
grep -Fq \
  '"rows":[{"id":"c","score":3},{"id":"e","score":1},{"id":"b","score":null}]' \
  <<<"$ranked_output"
grep -Fq '"rows_scanned":5' <<<"$ranked_output"
grep -Fq '"rows_materialized":5' <<<"$ranked_output"
grep -Fq '"output_rows":3' <<<"$ranked_output"

explain_output=$("$binary" explain \
  --definition "$message_definition" \
  --projection rows \
  --param needle=failure \
  --format json)
grep -Fq '"schema":"seq-observation-plan/v1"' <<<"$explain_output"
grep -Fq '"relation":"messages"' <<<"$explain_output"
grep -Fq '"corpus_read":false' <<<"$explain_output"

sessions_output=$("$binary" sessions \
  --root "$fixture_root" \
  --format json)
grep -Fq '"session_id":"fixture-session"' <<<"$sessions_output"

turns_output=$("$binary" turns --path "$rollout" --format json)
grep -Fq '"turn_id":"turn-1"' <<<"$turns_output"

two_turn_rollout=libs/trace_core/testdata/old_2025_08_root_meta.jsonl
limited_turns=$("$binary" turns \
  --path "$two_turn_rollout" \
  --limit 1 \
  --format json)
test "$(grep -o '"turn_index":' <<<"$limited_turns" | wc -l | tr -d ' ')" = 1

selected_turn=$("$binary" turns \
  --path "$two_turn_rollout" \
  --since 2025-08-01T10:01:01Z \
  --contains SECOND \
  --status complete \
  --format json)
grep -Fq '"turn_index":2' <<<"$selected_turn"
if grep -Fq '"turn_index":1' <<<"$selected_turn"; then
  exit 1
fi

inclusive_turn=$("$binary" turns \
  --path "$two_turn_rollout" \
  --until 2025-08-01T10:00:01Z \
  --format json)
grep -Fq '"turn_index":1' <<<"$inclusive_turn"
if grep -Fq '"turn_index":2' <<<"$inclusive_turn"; then
  exit 1
fi

detail_output=$("$binary" session-detail --path "$rollout" --format json)
grep -Fq '"authority_granted":false' <<<"$detail_output"
grep -Fq '"final_answer":"Observed FAILURE evidence"' <<<"$detail_output"

test "$("$binary" tool-lifecycle --path "$rollout" --format json)" = '[]'
test "$("$binary" session-graph --path "$rollout" --format json)" = '[]'

nested_all=$("$binary" query --path "$nested_outputs" --spec '{"dataset":"tool_results"}')
jq -e 'length == 6 and all(.[]; .source_adapter == "codex-rollout-jsonl/v1" and
  has("touched_paths_json") and has("file_op") and
  .has_failed_output_part == (.call_id == "batch" or .call_id == "progress"))' \
  <<<"$nested_all" >/dev/null
nested_results=$("$binary" query --path "$nested_outputs" \
  --spec '{"dataset":"tool_results","where":[{"field":"call_id","op":"exact","value":"batch"}],"select":["call_id","exit_code","source_event_id","output_parts_json"],"limit":1,"format":"json"}')
jq -e 'length == 1 and (.[0] | .source_event_id as $source |
  .output_parts_json as $parts |
  .exit_code == 0 and
  ($source | startswith("sha256:")) and
  ($parts | length) == 2 and
  ($parts | all(.source_event_id == $source)) and
  $parts[0].payload_pointer == "/output/0/text" and
  $parts[0].process_results[0].exit_code == 3 and
  $parts[0].process_results[0].process_status == "failed" and
  $parts[1].process_results[0].exit_code == 0 and
  $parts[1].process_results[0].process_status == "completed" and
  $parts[1].process_results[1].exit_code == null and
  $parts[1].process_results[1].process_status == "unknown")' \
  <<<"$nested_results" >/dev/null

nested_lifecycle=$("$binary" tool-lifecycle --path "$nested_outputs" --format json)
jq -e 'length == 6 and
  all(.[]; .has_failed_output_part == (.call_id == "batch" or .call_id == "progress")) and
  (map(select(.call_id == "progress"))[0] |
    .exit_code == null and
    (.output_parts_json | length) == 2 and
    .output_parts_json[0].process_results[0].process_status == "running" and
    .output_parts_json[1].process_results[0].exit_code == 7) and
  (map(select(.call_id == "readback"))[0] |
    (.output_parts_json[0].process_results | length) == 1 and
    .output_parts_json[0].process_results[0].exit_code == 0)' \
  <<<"$nested_lifecycle" >/dev/null

nested_detail=$("$binary" session-detail --path "$nested_outputs" --format json)
jq -e --argjson lifecycle "$nested_lifecycle" '.tools == $lifecycle' \
  <<<"$nested_detail" >/dev/null

tail_output=$("$binary" tail --path "$rollout" --once --format json)
grep -Fq '"entry_type":"session_meta"' <<<"$tail_output"
grep -Fq '"entry_type":"event_msg"' <<<"$tail_output"

find_output=$("$binary" find-session \
  --root "$fixture_root" \
  --session-id fixture-session \
  --format json)
grep -Fq '"session_id":"fixture-session"' <<<"$find_output"

slash_root="$cache_dir/slash-commands"
mkdir -p "$slash_root"
review='<command-name>/review</command-name><command-args>Check auth handling</command-args>'
cost='<command-name>/cost</command-name><command-args></command-args>'
jq -nc --arg review "$review" --arg cost "$cost" '
  def prompt($id; $parent; $text):
    {type:"user", sessionId:"slash", uuid:$id, parentUuid:$parent, turnOrigin:"user",
     message:{role:"user", content:$text}};
  prompt("review"; null; $review), prompt("cost"; "review"; $cost),
  {type:"assistant", uuid:"done", sessionId:"slash", parentUuid:"cost",
   message:{role:"assistant", id:"m", content:[{type:"text", text:"Done"}],
            stop_reason:"end_turn"}}' >"$slash_root/commands.jsonl"
slash_result=$("$binary" find-session --root "$slash_root" --prompt "Check auth handling")
jq -e --arg review "$review" 'length == 1 and .[0].first_user_prompt == $review and
  .[0].last_user_prompt == $review' <<<"$slash_result" >/dev/null
slash_status=$("$binary" index status --root "$slash_root")
jq -e '.files == 1 and .indexed == 1 and .reused == 1 and .parsed == 0' \
  <<<"$slash_status" >/dev/null
test "$("$binary" find-session --root "$slash_root" --prompt /cost)" = '[]'

datasets_output=$("$binary" datasets --format json)
grep -Fq '"dataset":"structured_values"' <<<"$datasets_output"
if grep -Eq 'actuat|universal|learnings|negative-ledger|synesthesia' \
  <<<"$datasets_output"
then
  exit 1
fi
if "$binary" datasets --root apps/seq/src/v1/fixtures >/dev/null 2>&1; then
  exit 1
fi

schema_output=$("$binary" dataset-schema \
  --dataset structured_values \
  --format json)
grep -Fq '"field":"json_pointer"' <<<"$schema_output"

query_output=$("$binary" query \
  --root "$fixture_root" \
  --spec '{"dataset":"messages","where":[{"field":"text","op":"contains","value":"failure","case_insensitive":true}],"select":["session_id","role","text"],"limit":5,"format":"json"}')
grep -Fq \
  '{"session_id":"fixture-session","role":"assistant","text":"Observed FAILURE evidence"}' \
  <<<"$query_output"
if "$binary" query \
  --limit 1 \
  --spec '{"dataset":"sessions","select":["session_id"]}' \
  >/dev/null 2>&1
then
  exit 1
fi
if "$binary" query \
  --path "$rollout" \
  --spec '{"dataset":"sessions","select":["session_id","session_id"],"format":"json"}' \
  >/dev/null 2>&1
then
  exit 1
fi

mkdir -p "$cache_dir/sessions"
cp "$rollout" "$cache_dir/sessions/rollout.jsonl"
index_output=$("$binary" index build \
  --root "$cache_dir/sessions" \
  --format json)
grep -Fq '"schema":"seq-index-result/v1"' <<<"$index_output"
grep -Fq '"action":"build"' <<<"$index_output"
grep -Fq '"files":1' <<<"$index_output"
grep -Fq '"indexed":1' <<<"$index_output"
grep -Fq '"parsed":1' <<<"$index_output"
test ! -e "$cache_dir/sessions/.seq-index.jsonl"
index_refresh=$("$binary" index refresh \
  --root "$cache_dir/sessions" \
  --format json)
grep -Fq '"reused":1' <<<"$index_refresh"
grep -Fq '"parsed":0' <<<"$index_refresh"
for action in build refresh; do
  if no_cache=$(env -u HOME -u SEQ_CACHE_DIR -u XDG_CACHE_HOME "$binary" index "$action" \
    --root "$cache_dir/sessions" --format json); then
    exit 1
  fi
  jq -e '.code == "CacheDirectoryUnavailable"' <<<"$no_cache" >/dev/null
done
printf '{"type":"paused"}\n' >"$cache_dir/sessions/stray.jsonl"
index_partial=$("$binary" index refresh --root "$cache_dir/sessions" --format json)
jq -e '.files == 2 and .failed_files == 1 and .indexed == 1' <<<"$index_partial" >/dev/null
sym_index=$(HOME="$sym_base/home" SEQ_CACHE_DIR="$sym_base/cache-link/sub" "$binary" index build \
  --root "$cache_dir/sessions" --format json)
jq -e '.indexed == 1' <<<"$sym_index" >/dev/null
test -d "$sym_base/real/cache-target/sub/index"
tilde_index=$(HOME="$sym_base/home" SEQ_CACHE_DIR='~/tilde-cache' "$binary" index build \
  --root "$cache_dir/sessions" --format json)
jq -e '.indexed == 1' <<<"$tilde_index" >/dev/null
test -d "$sym_base/home/tilde-cache/index"

multi_home="$cache_dir/multi-home"
multi_env() {
  HOME="$multi_home" CODEX_HOME="$multi_home/codex" CLAUDE_CONFIG_DIR="$multi_home/claude" \
    "$binary" "$@"
}
named_sources=(--source codex --source claude-code)
mkdir -p "$multi_home/codex/sessions/2026/12/19"
cp "$rollout" "$multi_home/codex/sessions/2026/12/19/rollout.jsonl"
if missing_source=$(multi_env sessions "${named_sources[@]}" --format json); then
  exit 1
fi
jq -e '.code == "SessionRootUnavailable"' <<<"$missing_source" >/dev/null
mkdir -p "$multi_home/claude/projects"
cp -R "$claude_fixtures/worker/proj" "$multi_home/claude/projects/-r"
named_out=$(multi_env sessions "${named_sources[@]}" --roots-only --exclude-current --format json)
jq -e --arg root "$claude_root_id" '(map(.session_id) | sort) == [$root, "fixture-session"]' \
  <<<"$named_out" >/dev/null
named_worker=$(multi_env session-detail "${named_sources[@]}" --session-id "$claude_worker_id" \
  --format json)
jq -e --arg root "$claude_root_id" '.session.control_parent_session_id == $root and
  .session.lineage_conflict == false' <<<"$named_worker" >/dev/null
if excluded_pi=$(PI_SESSION_FILE="$pi_session" multi_env tail "${named_sources[@]}" \
  --current --once --format json); then
  exit 1
fi
jq -e '.code == "CurrentSessionUnavailable"' <<<"$excluded_pi" >/dev/null
multi_out=$(multi_env sessions --source all --roots-only --format json)
jq -e 'length == 2 and
  any(.[]; .source_adapter == "codex-rollout-jsonl/v1") and
  any(.[]; .source_adapter == "claude-code-transcript-jsonl/v1")' <<<"$multi_out" >/dev/null
multi_excluded=$(CODEX_THREAD_ID=fixture-session multi_env sessions --source all --roots-only \
  --exclude-current --format json)
jq -e 'length == 1 and .[0].source_adapter == "claude-code-transcript-jsonl/v1"' \
  <<<"$multi_excluded" >/dev/null
for graph in session-self-join family-lineage; do
  observe_graph=(observe --definition "$claude_definitions/$graph.json" --projection rows
    "${named_sources[@]}" --format json)
  combined=$(multi_env "${observe_graph[@]}")
  jq -e --arg root "$claude_root_id" --arg worker "$claude_worker_id" '
    .corpus.adapter == "seq-multi-source/v1" and .authority_granted == false and
    (.data.rows | map(.session_id) | sort) == [$root, $worker, "fixture-session"]' \
    <<<"$combined" >/dev/null
  filtered=$(CODEX_THREAD_ID=fixture-session multi_env "${observe_graph[@]}" \
    --roots-only --exclude-current)
  jq -e --arg root "$claude_root_id" --arg digest "$(jq -r '.selection_digest' <<<"$combined")" '
    .data.rows == [{"session_id": $root}] and
    .selection.roots_only and .selection.exclude_current and
    .selection_digest != $digest' <<<"$filtered" >/dev/null
done
scope_digest() {
  multi_env observe --definition "$claude_definitions/session-self-join.json" \
    --projection rows --format json --exclude-current "$@" | jq -er '.selection_digest'
}
scope_a=$(CODEX_THREAD_ID=absent-a scope_digest "${named_sources[@]}")
scope_b=$(CODEX_THREAD_ID=absent-b scope_digest "${named_sources[@]}")
scope_all=$(CODEX_THREAD_ID=absent-a scope_digest --source all)
test "$scope_a" != "$scope_b"
test "$scope_a" != "$scope_all"

suffix_def="$cache_dir/suffix-def.json"
cat >"$suffix_def" <<'JSON'
{
  "schema": "seq-observation-definition/v1",
  "id": "example/suffix-smoke",
  "requires": {
    "abi": "seq-observation-abi/v1",
    "operators": ["scan", "derive", "project"]
  },
  "parameters": {},
  "selectors": ["path"],
  "relations": [
    {"name": "messages", "fields": ["text", "source_adapter"]}
  ],
  "inputs": [],
  "pipeline": [
    {"op": "scan", "relation": "messages", "as": "m"},
    {
      "op": "derive",
      "input": "m",
      "as": "d",
      "fields": [
        {
          "name": "tail",
          "type": "string",
          "expr": {"op": "text-suffix", "args": [{"field": "text"}, 8]}
        },
        {
          "name": "bytes",
          "type": "integer",
          "expr": {"op": "text-len", "args": [{"field": "text"}]}
        }
      ]
    },
    {"op": "project", "input": "d", "as": "out", "fields": ["tail", "bytes", "source_adapter"]}
  ],
  "projections": {
    "rows": {
      "relation": "out",
      "schema": "example/suffix-smoke/v1",
      "fields": ["tail", "bytes", "source_adapter"],
      "renderers": ["json"]
    }
  },
  "bounds": {"max_rows": 100, "max_output_bytes": 65536, "max_fold_states": 4}
}
JSON
suffix_obs=$("$binary" observe --definition "$suffix_def" --projection rows \
  --path "$rollout" --format json)
jq -e 'any(.data.rows[]; .tail == "evidence" and .bytes == 25 and
  .source_adapter == "codex-rollout-jsonl/v1")' \
  <<<"$suffix_obs" >/dev/null

# Chained Codex 0.180.0 paginated continuation forks (A -> B -> C), v2 spawn_agent
# attribution, forked subagent worker copied-prefix precedence, and fail-closed checks.
pag_root="$cache_dir/codex-paginated"
mkdir -p "$pag_root"
cat >"$pag_root/rollout-a.jsonl" <<'JSONL'
{"timestamp":"2026-12-28T17:56:02Z","ordinal":0,"type":"session_meta","payload":{"id":"pag-a","session_id":"pag-a","cli_version":"0.180.0","source":"vscode","thread_source":"user","history_mode":"paginated","multi_agent_version":"v2"}}
{"timestamp":"2026-12-28T17:56:03Z","ordinal":1,"type":"event_msg","payload":{"type":"task_started","turn_id":"ta-1"}}
{"timestamp":"2026-12-28T17:56:04Z","ordinal":2,"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12},"last_token_usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2,"reasoning_output_tokens":0,"total_tokens":12}}}}
{"timestamp":"2026-12-28T17:56:05Z","ordinal":3,"type":"event_msg","payload":{"type":"task_complete","turn_id":"ta-1"}}
JSONL
cat >"$pag_root/rollout-b.jsonl" <<'JSONL'
{"timestamp":"2026-12-28T21:52:35Z","ordinal":100,"type":"session_meta","payload":{"id":"pag-b","session_id":"pag-b","forked_from_id":"pag-a","forked_from_ordinal_exclusive":100,"cli_version":"0.180.0","source":"cli","thread_source":"user","history_mode":"paginated","history_base":{"thread_id":"pag-a","end_ordinal_exclusive":100,"end_byte_offset":4096},"multi_agent_version":"v2"}}
{"timestamp":"2026-12-28T21:52:36Z","ordinal":101,"type":"event_msg","payload":{"type":"task_started","turn_id":"tb-1"}}
{"timestamp":"2026-12-28T21:52:37Z","ordinal":102,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"call-b1","arguments":"{\"task_name\":\"w_fresh\"}"}}
{"timestamp":"2026-12-28T21:52:38Z","ordinal":103,"type":"response_item","payload":{"type":"function_call_output","call_id":"call-b1","output":"{\"task_name\":\"/root/w_fresh\"}"}}
{"timestamp":"2026-12-28T21:52:39Z","ordinal":104,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"call-b2","arguments":"{\"task_name\":\"w_fork\"}"}}
{"timestamp":"2026-12-28T21:52:40Z","ordinal":105,"type":"response_item","payload":{"type":"function_call_output","call_id":"call-b2","output":"{\"task_name\":\"/root/w_fork\"}"}}
{"timestamp":"2026-12-28T21:52:41Z","ordinal":106,"type":"token_usage_record","payload":{"thread_id":"pag-b","turn_id":"tb-1","session_id":"pag-b","response_id":"resp-b1","usage":{"input_tokens":30,"cached_input_tokens":20,"cache_write_input_tokens":0,"output_tokens":5,"reasoning_output_tokens":1,"total_tokens":35}}}
{"timestamp":"2026-12-28T21:52:42Z","ordinal":107,"type":"event_msg","payload":{"type":"task_complete","turn_id":"tb-1"}}
JSONL
cat >"$pag_root/rollout-c.jsonl" <<'JSONL'
{"timestamp":"2026-12-28T22:52:35Z","ordinal":200,"type":"session_meta","payload":{"id":"pag-c","session_id":"pag-c","forked_from_id":"pag-b","forked_from_ordinal_exclusive":200,"cli_version":"0.180.0","source":"cli","thread_source":"user","history_mode":"paginated","history_base":{"thread_id":"pag-b","end_ordinal_exclusive":200,"end_byte_offset":8192},"multi_agent_version":"v2"}}
{"timestamp":"2026-12-28T22:52:36Z","ordinal":201,"type":"event_msg","payload":{"type":"task_started","turn_id":"tc-1"}}
{"timestamp":"2026-12-28T22:52:37Z","ordinal":202,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"call-c1","arguments":"{\"task_name\":\"w_c\"}"}}
{"timestamp":"2026-12-28T22:52:38Z","ordinal":203,"type":"response_item","payload":{"type":"function_call_output","call_id":"call-c1","output":"{\"task_name\":\"/root/w_c\"}"}}
{"timestamp":"2026-12-28T22:52:39Z","ordinal":204,"type":"event_msg","payload":{"type":"task_complete","turn_id":"tc-1","last_agent_message":null,"error":{"message":"Flagged by policy","codex_error_info":"cyber_policy"}}}
JSONL
cat >"$pag_root/rollout-w-fresh.jsonl" <<'JSONL'
{"timestamp":"2026-12-28T21:53:00Z","ordinal":0,"type":"session_meta","payload":{"id":"pag-w-fresh","parent_thread_id":"pag-b","history_mode":"paginated","multi_agent_version":"v2","source":{"subagent":{"thread_spawn":{"parent_thread_id":"pag-b","depth":1,"agent_path":"/root/w_fresh","agent_nickname":"Gauss","agent_role":"worker"}}},"thread_source":"subagent"}}
{"timestamp":"2026-12-28T21:53:01Z","ordinal":1,"type":"event_msg","payload":{"type":"task_complete","turn_id":"tw-1"}}
JSONL
cat >"$pag_root/rollout-w-fork.jsonl" <<'JSONL'
{"timestamp":"2026-12-28T22:19:38Z","ordinal":0,"type":"session_meta","payload":{"id":"pag-w-fork","forked_from_id":"pag-b","subagent_history_start_ordinal":10,"parent_thread_id":"pag-b","history_mode":"paginated","multi_agent_version":"v2","source":{"subagent":{"thread_spawn":{"parent_thread_id":"pag-b","depth":1,"agent_path":"/root/w_fork","agent_nickname":"Pascal","agent_role":"worker"}}},"thread_source":"subagent"}}
{"timestamp":"2026-12-28T22:19:38Z","ordinal":1,"type":"session_meta","payload":{"id":"pag-b","forked_from_id":"pag-a","forked_from_ordinal_exclusive":100,"history_mode":"paginated","history_base":{"thread_id":"pag-a","end_ordinal_exclusive":100,"end_byte_offset":4096}}}
{"timestamp":"2026-12-28T22:19:38Z","ordinal":5,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"call-b1","arguments":"{}"}}
{"timestamp":"2026-12-28T22:19:38Z","ordinal":6,"type":"response_item","payload":{"type":"function_call_output","call_id":"call-b1","output":"{\"task_name\":\"/root/w_fresh\"}"}}
{"timestamp":"2026-12-28T22:19:39Z","ordinal":10,"type":"event_msg","payload":{"type":"task_started","turn_id":"twf-1"}}
{"timestamp":"2026-12-28T22:19:40Z","ordinal":11,"type":"event_msg","payload":{"type":"task_complete","turn_id":"twf-1"}}
JSONL

pag_found=$("$binary" find-session --root "$pag_root" --session-id pag-b --format json)
jq -e 'length == 1 and .[0].session_id == "pag-b" and
  .[0].spawned_worker_count == 2 and
  .[0].subagent_history_start_ordinal == 100 and
  .[0].parent_session_id == "pag-a"' <<<"$pag_found" >/dev/null
pag_c_found=$("$binary" find-session --root "$pag_root" --session-id pag-c --format json)
jq -e 'length == 1 and .[0].session_id == "pag-c" and
  .[0].spawned_worker_count == 1 and
  .[0].subagent_history_start_ordinal == 200 and
  .[0].parent_session_id == "pag-b" and
  .[0].status_reason == "task_complete_error"' <<<"$pag_c_found" >/dev/null
pag_c_turns=$("$binary" turns --path "$pag_root/rollout-c.jsonl" --format json)
jq -e 'length == 1 and .[0].status == "error" and
  .[0].status_reason == "task_complete_error" and
  .[0].error == "cyber_policy: Flagged by policy"' <<<"$pag_c_turns" >/dev/null
pag_detail=$("$binary" session-detail --path "$pag_root/rollout-b.jsonl" --format json)
jq -e '.warnings == [] and .session.spawned_worker_count == 2 and
  .session.subagent_history_start_ordinal == 100 and
  (.graph_edges | length) == 2' <<<"$pag_detail" >/dev/null
pag_graph=$("$binary" session-graph --root "$pag_root" --format json)
jq -e '([.[] | select(.parent_session_id == "pag-b" and .parent_path != null)] | length) == 2 and
  ([.[] | select(.parent_session_id == "pag-b" and .worker_path != null)] | length) == 2 and
  ([.[] | select(.parent_session_id == "pag-c" and .parent_path != null)] | length) == 1' \
  <<<"$pag_graph" >/dev/null
pag_wfork_detail=$("$binary" session-detail --path "$pag_root/rollout-w-fork.jsonl" --format json)
jq -e '.warnings == [] and .session.spawned_worker_count == 0 and
  .session.subagent_history_start_ordinal == 10' <<<"$pag_wfork_detail" >/dev/null
pag_bad_root="$cache_dir/codex-paginated-bad"
mkdir -p "$pag_bad_root"
cat >"$pag_bad_root/rollout-bad.jsonl" <<'JSONL'
{"timestamp":"2026-12-28T21:52:35Z","ordinal":100,"type":"session_meta","payload":{"id":"pag-bad","forked_from_id":"pag-a","forked_from_ordinal_exclusive":100,"history_mode":"paginated","history_base":{"thread_id":"wrong-parent","end_ordinal_exclusive":100,"end_byte_offset":4096}}}
{"timestamp":"2026-12-28T21:52:37Z","ordinal":102,"type":"response_item","payload":{"type":"function_call","name":"spawn_agent","call_id":"call-bad","arguments":"{}"}}
{"timestamp":"2026-12-28T21:52:38Z","ordinal":103,"type":"response_item","payload":{"type":"function_call_output","call_id":"call-bad","output":"{\"task_name\":\"/root/w_bad\"}"}}
JSONL
if pag_bad_out=$("$binary" find-session --root "$pag_bad_root" --session-id pag-bad --format json); then
  exit 1
fi
jq -e '.code == "PhysicalSourceWarningsPresent" and .warning_count == 1' <<<"$pag_bad_out" >/dev/null

capabilities=$("$binary" capabilities --format json)
grep -Fq '"schema":"seq-capabilities/v1"' <<<"$capabilities"
grep -Fq '"observation_abis":["seq-observation-abi/v1"]' <<<"$capabilities"
grep -Fq '"id":"scan","version":2' <<<"$capabilities"
grep -Fq '"id":"filter","version":3' <<<"$capabilities"
grep -Fq '"id":"project","version":1' <<<"$capabilities"
grep -Fq '"id":"derive","version":4' <<<"$capabilities"
jq -e '.expression_operators | index("text-len") != null' <<<"$capabilities" >/dev/null
grep -Fq '"id":"join","version":1' <<<"$capabilities"
grep -Fq '"id":"aggregate","version":2' <<<"$capabilities"
grep -Fq '"id":"sort","version":1' <<<"$capabilities"
grep -Fq '"id":"top-k","version":1' <<<"$capabilities"
grep -Fq '"id":"distinct","version":1' <<<"$capabilities"
grep -Fq '"id":"union","version":1' <<<"$capabilities"
grep -Fq '"id":"ordered-fold","version":3' <<<"$capabilities"
grep -Fq '"source_encodings":["jsonl","jsonl.zst"]' <<<"$capabilities"
grep -Fq '"id":"reachability","version":1' <<<"$capabilities"
grep -Fq '"opencode-prompt-history-jsonl/v1"' <<<"$capabilities"
grep -Fq '"pi-session-jsonl/v1"' <<<"$capabilities"
grep -Fq '"seq-command-error/v1"' <<<"$capabilities"
grep -Fq '"seq-definition-check-result/v1"' <<<"$capabilities"
grep -Fq '"seq-definition-description/v1"' <<<"$capabilities"
grep -Fq '"seq-index-result/v1"' <<<"$capabilities"
grep -Fq '"seq-observation-plan/v1"' <<<"$capabilities"
grep -Fq '"seq-observation-result/v2"' <<<"$capabilities"
if grep -Eq \
  'actuat|universal|learnings|negative-ledger|synesthesia|SKDC|SDR|EPG' \
  <<<"$capabilities"
then
  exit 1
fi

help_output=$("$binary" --help)
grep -Fq 'definition check' <<<"$help_output"
grep -Fq 'observe' <<<"$help_output"
if "$binary" skill-decision-audit --help >/dev/null 2>&1; then
  exit 1
fi
if "$binary" definition capture --help >/dev/null 2>&1; then
  exit 1
fi
if grep -Eq 'skill-decision-audit|execution-policy-compile|actuation-audit' \
  <<<"$help_output"
then
  exit 1
fi
