#!/usr/bin/env bash
# End-to-end checks of the jsonlkit binary. Usage: bash tests/cli.sh [path/to/jsonlkit]
set -euo pipefail
cd "$(dirname "$0")"
bin=$(realpath "${1:-../zig-out/bin/jsonlkit}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
same() { [[ "$2" == "$3" ]] || fail "$1"$'\n'"expected: $3"$'\n'"     got: $2"; echo "ok   $1"; }

set +e
out=$("$bin" check data/chat.jsonl --require messages); code=$?
set -e
same "check exits with 1 when it finds problems" "$code" "1"
same "check lists each problem" "$out" "data/chat.jsonl:4:47: the line ends before the JSON does (cut off, or a value split over two lines?)
data/chat.jsonl:5:1: empty line
data/chat.jsonl:6:1: a record should be a JSON object
data/chat.jsonl:7:1: missing the key \"messages\"
data/chat.jsonl: 7 records, 4 with problems"

same "a clean file passes" "$(printf '{"a":1}\n{"a":2}\n' | "$bin" check -)" "stdin: 2 records, no problems"

stats=$("$bin" stats data/chat.jsonl --json)
same "stats as JSON" "$(jq -c '[.records, .invalid, .empty, .keys.id.count, .keys.messages.types.array]' <<< "$stats")" "[7,1,1,4,3]"
"$bin" stats data/chat.jsonl | grep -q "^messages .* 3  75.0%  array$" || fail "stats table"
echo "ok   stats as a table"

same "dedupe ignores spacing" "$("$bin" dedupe data/chat.jsonl 2> "$work/err" | wc -l | tr -d ' ')" "5"
same "dedupe reports what it removed" "$(cat "$work/err")" "kept 5, removed 1 repeated"
"$bin" dedupe data/chat.jsonl --key id -o "$work/unique.jsonl" 2> /dev/null
same "dedupe by key" "$(grep -c '"c1"' "$work/unique.jsonl")" "1"

seq 1 2000 | sed 's/.*/{"n":&,"group":"g&"}/' > "$work/numbers.jsonl"
"$bin" split "$work/numbers.jsonl" --test 0.2 --val 0.1 --seed 3 2> "$work/split.txt"
total=$(cat "$work"/numbers.{train,test,val}.jsonl | wc -l | tr -d ' ')
same "split keeps every record" "$total" "2000"
test_count=$(wc -l < "$work/numbers.test.jsonl" | tr -d ' ')
(( test_count > 330 && test_count < 470 )) || fail "split test share: $test_count of 2000"
echo "ok   split follows the shares ($test_count test records)"
same "split names its files" "$(cut -d: -f1 "$work/split.txt" | xargs -n1 basename | tr '\n' ' ')" "numbers.train.jsonl numbers.test.jsonl numbers.val.jsonl "
cp "$work/numbers.test.jsonl" "$work/before.jsonl"
echo '{"n":"new"}' >> "$work/numbers.jsonl"
"$bin" split "$work/numbers.jsonl" --test 0.2 --val 0.1 --seed 3 -o "$work/again" 2> /dev/null
grep -vxF -f "$work/again.test.jsonl" "$work/before.jsonl" && fail "a record moved out of the test split"
echo "ok   adding records does not move old ones"

same "sample picks n" "$("$bin" sample "$work/numbers.jsonl" -n 25 --seed 1 | wc -l | tr -d ' ')" "25"
same "sample is repeatable" "$("$bin" sample "$work/numbers.jsonl" -n 5 --seed 1)" "$("$bin" sample "$work/numbers.jsonl" -n 5 --seed 1)"
same "shuffle keeps every record" "$("$bin" shuffle "$work/numbers.jsonl" --seed 2 | sort | cksum)" "$(sort "$work/numbers.jsonl" | cksum)"

set +e
"$bin" split "$work/numbers.jsonl" --test 0.7 --val 0.4 2> "$work/err"; code=$?
set -e
same "bad shares are refused" "$code:$(cat "$work/err")" "2:jsonlkit: --test and --val together must leave something for training"
set +e
"$bin" check nope.jsonl 2> "$work/err"; code=$?
set -e
same "missing files are explained" "$code:$(cat "$work/err")" "2:jsonlkit: no such file: nope.jsonl"
"$bin" --help | grep -q "^Usage: jsonlkit COMMAND FILE" || fail "help"
echo "ok   help"
echo "all CLI checks passed"
