#!/usr/bin/env bash
# Tests scripts/gen-mcp-permissions.sh against a synthetic inventory.
# shellcheck disable=SC2016 # jq programs use $ literally
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
gen="$root/scripts/gen-mcp-permissions.sh"
pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $1"; }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok; else bad "$d"; fi; }

t=$(mktemp -d "${TMPDIR:-/tmp}/mcp-test.XXXXXX")
trap 'rm -rf "$t"' EXIT

cat > "$t/inv.txt" <<'INV'
mcp__acme-mcp__get_item
mcp__acme-mcp__list_items
mcp__acme-mcp__search_items
mcp__acme-mcp__compare_versions
mcp__acme-mcp__describe_thing
mcp__acme-mcp__find_owner
mcp__acme-mcp__read_file
mcp__acme-mcp__view_page
mcp__acme-mcp__show_details
mcp__acme-mcp__explore_graph
mcp__acme-mcp__generate_file_link
mcp__acme-mcp__create_item
mcp__acme-mcp__update_item
mcp__acme-mcp__delete_item
mcp__acme-mcp__add_comment
mcp__acme-mcp__merge_request
mcp__acme-mcp__create_pipeline
mcp__acme-mcp__get_pipeline_variables
mcp__acme-mcp__get_secret_value
mcp__acme-mcp__list_tokens
mcp__acme-mcp__list_credentials
mcp__acme-mcp__get_profile_info
mcp__acme-mcp__run_job
mcp__acme-mcp__set_flag
mcp__acme-mcp__frobnicate_widget
mcp__exampledesk__get_ticket
mcp__exampledesk__send_message
mcp__exampledesk__ping
mcp__claude_ai_Sample__list_things
mcp__claude_ai_Sample__publish_thing
mcp__other-mcp__get_hidden
mcp__other-mcp__delete_hidden
INV

out="$t/out.json"
stdout=$(/bin/bash "$gen" --inventory "$t/inv.txt" --servers acme-mcp,exampledesk,claude_ai_Sample --out "$out" 2>"$t/err")
check "exit 0" test $? -eq 0
check "valid JSON with allow/ask arrays" jq -e '(.permissions.allow | type) == "array" and (.permissions.ask | type) == "array"' "$out"
for n in get_item list_items search_items compare_versions describe_thing find_owner read_file view_page show_details explore_graph generate_file_link; do
  check "allow: $n" jq -e --arg n "mcp__acme-mcp__$n" '.permissions.allow | index($n) != null' "$out"
done
for n in create_item update_item delete_item add_comment merge_request create_pipeline get_pipeline_variables get_secret_value list_tokens list_credentials get_profile_info run_job set_flag; do
  check "ask: $n" jq -e --arg n "mcp__acme-mcp__$n" '.permissions.ask | index($n) != null' "$out"
  check "not allow: $n" jq -e --arg n "mcp__acme-mcp__$n" '.permissions.allow | index($n) == null' "$out"
done
check "ask beats allow (create_pipeline, get_pipeline_variables)" jq -e '(.permissions.allow | map(select(test("pipeline"))) | length) == 0' "$out"
check "other server: allow+ask" jq -e '(.permissions.allow | index("mcp__exampledesk__get_ticket") != null) and (.permissions.ask | index("mcp__exampledesk__send_message") != null)' "$out"
check "underscored server name handled" jq -e '(.permissions.allow | index("mcp__claude_ai_Sample__list_things") != null) and (.permissions.ask | index("mcp__claude_ai_Sample__publish_thing") != null)' "$out"
check "unclassified gets no rule" jq -e '[.permissions.allow[], .permissions.ask[]] | any(test("frobnicate|ping")) | not' "$out"
check "unclassified reported on stderr" bash -c "grep -qx 'unclassified: mcp__acme-mcp__frobnicate_widget' '$t/err' && grep -qx 'unclassified: mcp__exampledesk__ping' '$t/err'"
check "servers filter: unlisted server ignored" jq -e '[.permissions.allow[], .permissions.ask[]] | any(test("other-mcp")) | not' "$out"
check "summary is counts only" bash -c "echo '$stdout' | grep -q 'allow=13 ask=15 unclassified=2' && ! echo '$stdout' | grep -q 'mcp__'"
check "verbose lists names" bash -c "/bin/bash '$gen' --inventory '$t/inv.txt' --servers exampledesk --out '$t/v.json' --verbose 2>/dev/null | grep -q 'allow: mcp__exampledesk__get_ticket'"

cp "$out" "$t/first.json"
/bin/bash "$gen" --inventory "$t/inv.txt" --servers acme-mcp,exampledesk,claude_ai_Sample --out "$out" >/dev/null 2>&1
check "idempotent output" cmp -s "$out" "$t/first.json"
# input order must not matter
sort -r "$t/inv.txt" > "$t/inv-rev.txt"
/bin/bash "$gen" --inventory "$t/inv-rev.txt" --servers acme-mcp,exampledesk,claude_ai_Sample --out "$t/rev.json" >/dev/null 2>&1
check "order-independent output" cmp -s "$t/rev.json" "$t/first.json"

# default --out creates local/ under the repo root only when asked; use --out here.
check "creates parent dir for --out" bash -c "/bin/bash '$gen' --inventory '$t/inv.txt' --servers exampledesk --out '$t/deep/er/x.json' >/dev/null 2>&1 && test -f '$t/deep/er/x.json'"

# Leftmost-verb classification (read verbs with write-word nouns stay allow).
cat > "$t/verbs.txt" <<'INV2'
mcp__acme-mcp__get_merge_request
mcp__acme-mcp__get_merge_request_changes
mcp__acme-mcp__list_merge_requests
mcp__acme-mcp__list_my_merge_requests
mcp__acme-mcp__list_merge_request_approval_rules
mcp__acme-mcp__list_project_approval_rules
mcp__acme-mcp__get_create_meta
mcp__acme-mcp__list_transitions
mcp__acme-mcp__list_comments
mcp__acme-mcp__merge_merge_request
mcp__acme-mcp__create_merge_request
mcp__acme-mcp__reply_to_merge_request_discussion
mcp__acme-mcp__rebase_merge_request
mcp__acme-mcp__mark_chat_conversation_read
mcp__acme-mcp__get_pipeline_variables
mcp__acme-mcp__create_pipeline
mcp__acme-mcp__widget_status
mcp__acme-mcp__get_or_create_x
mcp__acme-mcp__list_and_delete_x
mcp__acme-mcp__search_and_replace
mcp__acme-mcp__get_and_set_x
mcp__acme-mcp__find_or_create_x
mcp__acme-mcp__generate_and_send_email
mcp__acme-mcp__purge_search_index
mcp__acme-mcp__refresh_materialized_view
mcp__acme-mcp__get_api_key
mcp__acme-mcp__get_env_vars
mcp__acme-mcp__get_item_and_owner
mcp__acme-mcp__gitlab_get_thing
mcp__acme-mcp__thing_get_report
INV2
/bin/bash "$gen" --inventory "$t/verbs.txt" --servers acme-mcp --out "$t/verbs.json" >/dev/null 2>"$t/verbs.err"
for n in get_merge_request get_merge_request_changes list_merge_requests list_my_merge_requests list_merge_request_approval_rules list_project_approval_rules get_create_meta list_transitions list_comments; do
  check "verb allow: $n" jq -e --arg n "mcp__acme-mcp__$n" '.permissions.allow | index($n) != null' "$t/verbs.json"
done
for n in merge_merge_request create_merge_request reply_to_merge_request_discussion rebase_merge_request mark_chat_conversation_read get_pipeline_variables create_pipeline; do
  check "verb ask: $n" jq -e --arg n "mcp__acme-mcp__$n" '.permissions.ask | index($n) != null' "$t/verbs.json"
done
for n in get_or_create_x list_and_delete_x search_and_replace get_and_set_x find_or_create_x generate_and_send_email purge_search_index refresh_materialized_view get_api_key get_env_vars; do
  check "compound/sensitive ask: $n" jq -e --arg n "mcp__acme-mcp__$n" '.permissions.ask | index($n) != null' "$t/verbs.json"
done
check "compound all-read stays allow" jq -e '.permissions.allow | index("mcp__acme-mcp__get_item_and_owner") != null' "$t/verbs.json"
check "service prefix before read verb allowed" jq -e '.permissions.allow | index("mcp__acme-mcp__gitlab_get_thing") != null' "$t/verbs.json"
check "unknown lead word before read verb unclassified" bash -c "grep -qx 'unclassified: mcp__acme-mcp__thing_get_report' '$t/verbs.err'"
check "verb: no-verb name unclassified" grep -qx 'unclassified: mcp__acme-mcp__widget_status' "$t/verbs.err"

# --check
cp "$t/inv.txt" "$t/same.txt"
check "check: identical lists exit 0" /bin/bash "$gen" --inventory "$t/inv.txt" --servers acme-mcp,exampledesk --check "$t/same.txt"
{ grep -v 'get_item$' "$t/inv.txt"; echo mcp__acme-mcp__get_brand_new; echo mcp__other-mcp__get_unrelated; } > "$t/new.txt"
res=$(/bin/bash "$gen" --inventory "$t/inv.txt" --servers acme-mcp,exampledesk --check "$t/new.txt" 2>&1)
rc=$?
check "check: drift exits 1" test "$rc" -eq 1
check "check: reports added" bash -c "echo '$res' | grep -qx 'added: mcp__acme-mcp__get_brand_new'"
check "check: reports removed" bash -c "echo '$res' | grep -qx 'removed: mcp__acme-mcp__get_item'"
check "check: out-of-scope drift ignored" bash -c "! echo '$res' | grep -q other-mcp"

# argument errors
check "missing --inventory fails" bash -c "! /bin/bash '$gen' --servers a >/dev/null 2>&1"
check "missing --servers fails" bash -c "! /bin/bash '$gen' --inventory '$t/inv.txt' >/dev/null 2>&1"
check "absent inventory fails" bash -c "! /bin/bash '$gen' --inventory '$t/none.txt' --servers a >/dev/null 2>&1"
check "bash -n" /bin/bash -n "$gen"

echo "pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
