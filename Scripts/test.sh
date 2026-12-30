set -euo pipefail
if [[ "$1" == mac ]]; then
    if [[ -z "${FILTER:-}" ]]; then python3 Tests/Distribution/test_altstore.py; fi
    command=(swift test --no-parallel --filter "${FILTER:-Voxline}")
else
    command=(Scripts/compile_and_run_ios.sh "$2" debug "$1")
fi
if [[ "${QUIET:-0}" != 1 && -z "${FILTER:-}" ]]; then exec "${command[@]}"; fi

mkdir -p tmp/tests
log=$(mktemp "tmp/tests/$1.XXXXXX")
echo "Log: $log"
if [[ "${QUIET:-0}" == 1 ]]; then
    status=0
    "${command[@]}" > "$log" 2>&1 || status=$?
    if (( status )); then
        grep -E -C 2 'error:|✘|failed|Failure' "$log" | tail -60 || tail -20 "$log"
        exit "$status"
    fi
    awk '/Test run with [1-9]|TEST SUCCEEDED/ {print} /Executed [1-9]/ {ui=$0} END {if (ui) print ui}' "$log"
else
    "${command[@]}" 2>&1 | tee "$log"
fi
if [[ -n "${FILTER:-}" ]] && ! grep -Eq 'Test run with [1-9]|Executed [1-9]' "$log"; then
    echo "No tests matched FILTER=$FILTER" >&2
    exit 1
fi
