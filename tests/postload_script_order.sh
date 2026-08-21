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

postload_line=$(grep -n 'postloadScripts' "$snippet" | tail -n 1 | cut -d: -f1 || true)
reset_line=$(grep -n 'processReset();' "$snippet" | tail -n 1 | cut -d: -f1 || true)

if [ -z "$postload_line" ] || [ -z "$reset_line" ] || [ "$postload_line" -le "$reset_line" ]; then
	echo "postload scripts must execute after the RPG Maker script loop" >&2
	exit 1
fi

if grep -q 'postloadExc' "$snippet"; then
	echo "postload scripts must not be skipped by the stale exception guard" >&2
	exit 1
fi

echo "postload script order is valid"
