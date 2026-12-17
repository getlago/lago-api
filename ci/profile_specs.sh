#!/usr/bin/env bash
set -euo pipefail

category=${1:?Specify a spec category}
case "$category" in
  requests|services|models|serializers|jobs|scenarios) paths=("spec/$category") ;;
  graphql-mutations) paths=(spec/graphql/mutations) ;;
  graphql) paths=(spec/graphql --exclude-pattern 'mutations/**/*_spec.rb') ;;
  other) paths=(spec --exclude-pattern '{requests,services,models,serializers,jobs,scenarios,graphql}/**/*_spec.rb,integration/**/*_integration_spec.rb') ;;
  *) echo "Unknown spec category: $category" >&2; exit 1 ;;
esac

report="tmp/test_prof/$category"
mkdir -p "$report"
dump="tmp/test_prof/stack-prof-report-cpu-total-$category.dump"
spec_log="tmp/rspec-$category.txt"
rm -f "$dump" "$report/cpu.dump" "$report/cpu.txt" "$report/summary.txt" "$spec_log"

status=0
FPROF=1 RD_PROF=1 RD_PROF_TOP=20 EVENT_PROF_TOP=20 \
  EVENT_PROF=sql.active_record,factory_bot.run_factory,perform.active_job \
  TEST_STACK_PROF=1 TEST_STACK_PROF_MODE=cpu TEST_STACK_PROF_RAW=0 TEST_PROF_REPORT="$category" \
  bundle exec rspec "${paths[@]}" --tag '~billing_scale' --format progress --out "$spec_log" \
  | tee "$report/test-prof.txt" || status=$?
if [[ -f "$spec_log" ]]; then
  cat "$spec_log"
fi

{
  if [[ -f "$spec_log" ]]; then
    grep -Eo 'Finished in .*|[0-9]+ examples?, [0-9]+ failures?[^[:cntrl:]]*|Randomized with seed [0-9]+' "$spec_log" || true
  fi
  grep -E '^\[TEST PROF INFO\] (RSpecDissect report|EventProf results|Factories usage)|^ ?Total' "$report/test-prof.txt" || true
} > "$report/summary.txt"

# Preserve profiles even when a spec fails, without hiding the failure.
if [[ -f "$dump" ]]; then
  report_status=0
  mv "$dump" "$report/cpu.dump" &&
    bundle exec stackprof "$report/cpu.dump" --text --limit 30 | tee "$report/cpu.txt" || report_status=$?
  if (( status == 0 )); then
    status=$report_status
  fi
fi
if (( status != 0 )); then
  exit "$status"
fi
grep -Eq '^[1-9][0-9]* examples?, ' "$report/summary.txt"
