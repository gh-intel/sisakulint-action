#!/usr/bin/env bash
# Runs sisakulint, writes annotations and outputs, and applies the fail-on gate.
set -euo pipefail

if [[ -n "$SISAKULINT_WORKDIR" ]]; then
  cd "$SISAKULINT_WORKDIR"
fi

case "$SISAKULINT_AUTOFIX" in
  off|on|dry-run) ;;
  *) echo "::error::autofix must be one of: off, on, dry-run (got: $SISAKULINT_AUTOFIX)"; exit 1 ;;
esac
case "$SISAKULINT_FAIL_ON" in
  none|low|medium|high|critical) ;;
  *) echo "::error::fail-on must be one of: none, low, medium, high, critical (got: $SISAKULINT_FAIL_ON)"; exit 1 ;;
esac

# The action's sarif-file is relative to the working directory of the scan.
sarif="$SISAKULINT_SARIF"
case "$sarif" in /*) ;; *) sarif="$PWD/$sarif" ;; esac
mkdir -p "$(dirname "$sarif")"
report="$(mktemp)"

flags=()
if [[ -n "$SISAKULINT_CONFIG" ]]; then
  flags+=(--config "$SISAKULINT_CONFIG")
fi
if [[ "$SISAKULINT_ONLINE" == "true" ]]; then
  flags+=(--online --repo "$GITHUB_REPOSITORY")
fi
# xargs splits like a shell does for quotes, without running anything.
if [[ -n "$SISAKULINT_ARGS" ]]; then
  split="$(printf '%s' "$SISAKULINT_ARGS" | xargs printf '%s\n')"
  while IFS= read -r arg; do flags+=("$arg"); done <<<"$split"
fi

if [[ "$SISAKULINT_AUTOFIX" == "dry-run" ]]; then
  echo "::group::Proposed fixes"
  sisakulint --fix=all --dry-run "${flags[@]+"${flags[@]}"}" || true
  echo "::endgroup::"
elif [[ "$SISAKULINT_AUTOFIX" == "on" ]]; then
  flags=(--fix=all "${flags[@]+"${flags[@]}"}")
fi

echo "::group::sisakulint scan"
code=0
sisakulint --report "$report" --sarif "$sarif" "${flags[@]+"${flags[@]}"}" || code=$?
echo "::endgroup::"

# 0-31 is a sum of bits; anything above means no usable report.
if (( code > 31 && code != 70 )) || [[ ! -s "$report" || ! -s "$sarif" ]]; then
  echo "::error::sisakulint did not finish (exit=$code)"
  exit 1
fi

jq -r '
  def data: gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A");
  def prop: data | gsub(":"; "%3A") | gsub(","; "%2C");
  .findings[]
  | (if .severity == "critical" or .severity == "high" then "error" else "warning" end) as $level
  | "::\($level) file=\(.location.file.input | prop),line=\(.location.line),col=\(.location.column),title=\("sisakulint[\(.args.kind_id // .rule)]" | prop)::\(.detected // .rule | data)"
' "$report"

total="$(jq '.findings | length' "$report")"
failing="$(jq --arg min "$SISAKULINT_FAIL_ON" '
  {info: 0, low: 1, medium: 2, high: 3, critical: 4} as $order
  | if $min == "none" then 0
    else [.findings[] | select($order[.severity] >= $order[$min])] | length end
' "$report")"
{
  echo "findings=$total"
  echo "failing-findings=$failing"
  echo "sarif-file=$sarif"
} >>"$GITHUB_OUTPUT"
echo "total=$total failing=$failing threshold=$SISAKULINT_FAIL_ON exit=$code"

# Bit 4: internal error. Bit 16: an input could not be read. 70: a fix could not be written.
if (( code == 70 )); then
  echo "::error::sisakulint could not write every fix"
  exit 1
fi
if (( code & 4 )); then
  echo "::error::sisakulint had an internal error"
  exit 1
fi
if (( code & 16 )) && [[ "$SISAKULINT_FAIL_ON" != "none" ]]; then
  echo "::error::sisakulint could not read every input"
  exit 1
fi
(( failing == 0 ))
