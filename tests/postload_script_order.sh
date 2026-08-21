#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
config_h="$root/src/config.h"
config_cpp="$root/src/config.cpp"
binding="$root/binding-mri/binding-mri.cpp"
mruby_binding="$root/binding-mruby/binding-mruby.cpp"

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

mri_hook_line=$(grep -n 'runPostloadScripts(conf)' "$snippet" | head -n 1 | cut -d: -f1 || true)
mri_eval_line=$(grep -n 'evalString(string' "$snippet" | head -n 1 | cut -d: -f1 || true)
mri_error_line=$(awk -v hook="$mri_hook_line" -v eval="$mri_eval_line" \
	'NR > hook && NR < eval && /rb_errinfo\(\)/ { print NR; exit }' "$snippet")
mri_string_guard_line=$(awk -v hook="$mri_hook_line" -v eval="$mri_eval_line" \
	'NR > hook && NR < eval && /RB_GC_GUARD\(string\)/ { print NR; exit }' "$snippet")
mri_fname_guard_line=$(awk -v hook="$mri_hook_line" -v eval="$mri_eval_line" \
	'NR > hook && NR < eval && /RB_GC_GUARD\(fname\)/ { print NR; exit }' "$snippet")

if [ -z "$mri_error_line" ]; then
	echo "MRI must check postload exceptions before evaluating MAIN" >&2
	exit 1
fi

if [ -z "$mri_string_guard_line" ] || [ -z "$mri_fname_guard_line" ]; then
	echo "MRI must keep eval values alive across postload hooks" >&2
	exit 1
fi

mri_postload_snippet=$(mktemp "${TMPDIR:-/tmp}/mkxp-mri-postload.XXXXXX")
trap 'rm -f "$snippet" "$mri_postload_snippet"' EXIT HUP INT TERM

awk '
/^static void runPostloadScripts\(const Config &conf\)/ { inside = 1 }
inside { print }
inside && /^}/ { exit }
' "$binding" > "$mri_postload_snippet"

if ! awk '
/!NIL_P\(rb_errinfo\(\)\)/ { checked = 1 }
checked && /break;/ { found = 1; exit }
END { exit !found }
' "$mri_postload_snippet"; then
	echo "MRI must stop postload scripts after the first hook error" >&2
	exit 1
fi

if ! grep -q 'if (!postloadExecuted && NIL_P(rb_errinfo()))' "$snippet"; then
	echo "MRI fallback must not run after a script error" >&2
	exit 1
fi

mruby_snippet=$(mktemp "${TMPDIR:-/tmp}/mkxp-mruby-postload.XXXXXX")
trap 'rm -f "$snippet" "$mri_postload_snippet" "$mruby_snippet"' EXIT HUP INT TERM

awk '
/^runRMXPScripts\(mrb_state \*mrb, mrbc_context \*ctx\)/ { inside = 1 }
inside { print }
inside && /^static void mrbBindingExecute/ { exit }
' "$mruby_binding" > "$mruby_snippet"

mruby_main_line=$(grep -n 'isMainScript' "$mruby_snippet" | head -n 1 | cut -d: -f1 || true)
mruby_hook_line=$(grep -n 'runPostloadScripts' "$mruby_snippet" | head -n 1 | cut -d: -f1 || true)
mruby_eval_line=$(grep -n 'mrb_load_nstring_cxt' "$mruby_snippet" | head -n 1 | cut -d: -f1 || true)
mruby_hook_count=$(grep -c 'runPostloadScripts' "$mruby_snippet" || true)
mruby_error_line=$(awk -v hook="$mruby_hook_line" -v eval="$mruby_eval_line" \
	'NR > hook && NR < eval && /mrb->exc/ { print NR; exit }' "$mruby_snippet")
mruby_restore_line=$(awk -v hook="$mruby_hook_line" -v eval="$mruby_eval_line" \
	'NR > hook && NR < eval && /ctx->filename = RSTRING_PTR\(scriptName\)/ { print NR; exit }' "$mruby_snippet")
mruby_decode_failed_line=$(grep -n 'decodeFailed = true' "$mruby_snippet" | head -n 1 | cut -d: -f1 || true)
mruby_fallback_guard_line=$(grep -n 'if (!postloadExecuted && !decodeFailed)' "$mruby_snippet" | head -n 1 | cut -d: -f1 || true)

if [ -z "$mruby_main_line" ] || [ -z "$mruby_hook_line" ] || [ -z "$mruby_eval_line" ] || \
	[ "$mruby_main_line" -ge "$mruby_hook_line" ] || [ "$mruby_hook_line" -ge "$mruby_eval_line" ] || \
	[ "$mruby_hook_count" -lt 2 ] || [ -z "$mruby_error_line" ] || [ -z "$mruby_restore_line" ] || \
	[ -z "$mruby_decode_failed_line" ] || [ -z "$mruby_fallback_guard_line" ] || \
	[ "$mruby_decode_failed_line" -ge "$mruby_fallback_guard_line" ]; then
	echo "MRuby must run postload scripts before MAIN and stop after hook errors" >&2
	exit 1
fi

echo "postload script order is valid"
