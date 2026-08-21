#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
config_h="$root/src/config.h"
config_cpp="$root/src/config.cpp"
binding="$root/binding-mri/binding-mri.cpp"

grep -q 'std::set<std::string> postloadScripts;' "$config_h" || {
	echo "postloadScripts is missing from Config" >&2
	exit 1
}

grep -q '"postloadScript"' "$config_cpp" || {
	echo "postloadScript is missing from the config parser" >&2
	exit 1
}

snippet=$(mktemp "${TMPDIR:-/tmp}/mkxp-postload.XXXXXX")
trap 'rm -f "$snippet"' EXIT HUP INT TERM

awk '
/^static void runRMXPScripts\(BacktraceData &btData\)/ { inside = 1 }
inside { print }
inside && /^static void showExc/ { exit }
' "$binding" > "$snippet"

main_line=$(grep -n 'isMainScript(scriptName)' "$snippet" | head -n 1 | cut -d: -f1 || true)
eval_line=$(grep -n 'evalString(string' "$snippet" | head -n 1 | cut -d: -f1 || true)
hook_lines=$(grep -n 'runPostloadScripts(conf)' "$snippet" | cut -d: -f1 || true)
fallback_line=$(grep -n 'processReset();' "$snippet" | tail -n 1 | cut -d: -f1 || true)

first_hook=$(printf '%s\n' "$hook_lines" | head -n 1)
last_hook=$(printf '%s\n' "$hook_lines" | tail -n 1)

if [ -z "$main_line" ] || [ -z "$eval_line" ] || [ -z "$first_hook" ] || [ -z "$last_hook" ] || [ "$first_hook" -ge "$eval_line" ] || [ -z "$fallback_line" ] || [ "$last_hook" -le "$fallback_line" ]; then
	echo "postload scripts must run before MAIN and have a post-loop fallback" >&2
	exit 1
fi

if grep -q 'postloadExc' "$snippet"; then
	echo "postload scripts must not be skipped by the stale exception guard" >&2
	exit 1
fi

echo "postload script order is valid"
