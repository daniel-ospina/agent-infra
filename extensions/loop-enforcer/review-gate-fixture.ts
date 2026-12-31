import { APPROACH_CYCLE } from "./review-scale.ts";

/**
 * #838 — the ONE approved L1 fixer-loop fence, byte-for-byte.
 *
 * The decisive simplification: this pin is EXACT TEXT. Earlier revisions tried
 * to *observe* the fence by executing the markdown in bash and parsing its
 * stdout — first-match, then last-match, then behind a statement allowlist.
 * Three review cycles found three holes, all of the same family ("pin vacuity",
 * threat class 5):
 *
 *   1. `printf "BOUND=%d\n" 2` forged the marker a first-match regex read
 *      (37/0 green while the real loop executed the 10-cycle cap).
 *   2. The sentinel + last-match fix fell to shadowed `command`/`[`/`builtin`/
 *      `printf`.
 *   3. The allowlist fix fell to an allowlist-clean DECOY block placed earlier:
 *      the selector bound to the first matching block while the aggregator
 *      summed every block, so the real fence was never checked and never
 *      executed — the pin returned `[]` while the fence executed `BOUND=20`.
 *
 * Executing attacker-influenceable text and parsing its output is what made
 * every one of those forgeries possible, so the observation channel is GONE:
 * no bash execution, no stdout parsing, no regex extraction of the bound. The
 * doc must contain this one block, exactly once. Any edit to it — a commented-out
 * branch, `CLASS_BOUND=10` → `100`, a forged marker — changes the text and fails the
 * pin, and there is nothing left to forge. The harness (`execFileSync`,
 * `BOUND_SENTINEL`, the statement allowlist, the last-match read) is deleted, not
 * kept as dead weight. What this does NOT claim is stated in the LIMIT below:
 * it polices the approved block and the guard's reachability, not arbitrary
 * extra prose elsewhere in the document.
 */
export const CANONICAL_JOINT_VALIDATOR = [
  "JOINT_VALIDATOR='",
  "    const [cycle, raw] = process.argv.slice(1);",
  "    const e = process.env;",
  "    const text = s => typeof s === \"string\" && s.trim().length > 0 && !/[\\u0000-\\u001f\\u007f-\\u009f\\u2028\\u2029]/.test(s);",
  "    const required = [e.RESEARCH_SOURCE, e.RESEARCH_DIRECTION, e.PROGRESS_EVIDENCE,",
  "      e.APPROACH_CLASS, e.APPROACH_EVIDENCE, e.DIAGNOSIS_CAUSE, e.DIAGNOSIS_REASON,",
  "      e.DIAGNOSIS_SOURCE, e.DIAGNOSIS_ALTERNATIVE];",
  "    const refutation = [e.APPROACH_REFUTATION, e.APPROACH_REFUTATION_EVIDENCE];",
  "    const bounds = [e.DIAGNOSIS_TARGET, e.DIAGNOSIS_STOPPING_INVARIANT];",
  "    if (e.APPROACH_CYCLE !== cycle || e.DIAGNOSIS_CYCLE !== cycle ||",
  "        ![\"sound\", \"whack-a-mole-reframe\"].includes(e.APPROACH_CHECK) ||",
  "        e.DIAGNOSIS_CLASS !== e.APPROACH_CLASS ||",
  "        ![...bounds, ...refutation].every(s => s === undefined || text(s))) process.exit(1);",
  "    if (e.DIAGNOSIS_ACTION === \"change-direction\") required.push(...bounds);",
  "    else if (e.DIAGNOSIS_ACTION !== \"continue\") process.exit(1);",
  "    else if (e.APPROACH_CHECK !== \"sound\") required.push(...refutation);",
  "    if (!required.every(text)) process.exit(1);",
  "    const issues = JSON.parse(raw);",
  "    if (!Array.isArray(issues)) process.exit(1);",
  "    const dispatch = [], pending = [];",
  "    for (const issue of issues) {",
  "      if (issue.defect_class === e.APPROACH_CLASS) dispatch.push(issue);",
  "      else pending.push(issue);",
  "    }",
  "    if (!dispatch.length) process.exit(1);",
  "    console.log(JSON.stringify(dispatch) + \"\\t\" + JSON.stringify(pending));",
  "  '",
].join("\n");

export const CANONICAL_L1_FENCE = [
  "RESERVED_FROM=$CYCLE",
  "CYCLE=$((CYCLE + 1))",
  "# Initial checkpoints from proportional-gates. Declared threats require earlier proof.",
  "# adversarial-bound: cap=2",
  "BOUND=$CLASS_BOUND",
  "if [ \"${ADVERSARIAL_BOUND:-0}\" = \"1\" ] && [ \"$BOUND\" -gt 2 ]; then BOUND=2; fi",
  "DISPATCH_ISSUES_JSON=\"$SURVIVING_ISSUES_JSON\"",
  "PENDING_ISSUES_JSON='[]'",
  "joint_review_allows_repair() {",
  `  if (( CYCLE <= ${APPROACH_CYCLE} )); then`,
  "    node -e '",
  "      if (process.argv.slice(1).some(v => /[\\u0000-\\u0009\\u000b-\\u001f\\u007f-\\u009f\\u2028\\u2029]/.test(v))) process.exit(1);",
  "    ' -- \"${RESEARCH_SOURCE:-}\" \"${RESEARCH_DIRECTION:-}\" \"${PROGRESS_EVIDENCE:-}\"",
  "    return $?",
  "  fi",
  "  local partition",
  "  export RESEARCH_SOURCE RESEARCH_DIRECTION PROGRESS_EVIDENCE \"${JOINT_FIELDS[@]}\"",
  "  partition=$(node -e \"$JOINT_VALIDATOR\" -- \"$((CYCLE - 1))\" \"$SURVIVING_ISSUES_JSON\") || return 1",
  "  IFS=$'\\t' read -r DISPATCH_ISSUES_JSON PENDING_ISSUES_JSON <<< \"$partition\"",
  "}",
  `if [ "\${ACTIONABLE:-}" != true ] || { (( CYCLE > BOUND || CYCLE > ${APPROACH_CYCLE} || \${REQUIRE_FRESH_PROOF:-0} )) && ! {`,
  "  { [ \"$RISK_CLASS\" = low ] || [ \"$RISK_CLASS\" = low-medium ] ||",
  "    [ \"$RISK_CLASS\" = medium-high ] || [ \"$RISK_CLASS\" = high ]; } &&",
  "  [[ ( \"$CYCLE\" = 1 ||",
  "       ( \"${RESEARCH_CYCLE:-}\" = \"$((CYCLE - 1))\" && \"${CYCLE_FILE_COUNT:-}\" =~ ^[1-9][0-9]*$ &&",
  "         \"${RESEARCH_SOURCE:-}\" =~ [^[:space:]] && \"${RESEARCH_DIRECTION:-}\" =~ [^[:space:]] &&",
  "         \"${PROGRESS_EVIDENCE:-}\" =~ [^[:space:]] ) ) ]] &&",
  "  joint_review_allows_repair",
  "}; }; then",
  "  CYCLE=$RESERVED_FROM",
  "  DISPATCH_ISSUES_JSON='[]'",
  "  PENDING_ISSUES_JSON=\"$SURVIVING_ISSUES_JSON\"",
  "  if [ \"$BOUND\" -eq 0 ]; then EXIT_REASON=\"no-loop-budget\"",
  "  elif [ \"${ADVERSARIAL_BOUND:-0}\" = \"1\" ] && [ \"$BOUND\" -eq 2 ]; then EXIT_REASON=\"adversarial-capped\"",
  "  elif [ \"$BOUND\" -eq 10 ]; then EXIT_REASON=\"cycle-cap\"",
  "  else EXIT_REASON=\"proportional-capped\"; fi",
  "  break",
  "fi",
  "if [ \"${REQUIRE_FRESH_PROOF:-0}\" = 1 ] && ! save_replacement; then",
  "  EXIT_REASON=\"tool-unavailable\"; STATUS_READY=false; break",
  "fi",
  "unset RESEARCH_CYCLE RESEARCH_SOURCE RESEARCH_DIRECTION ACTIONABLE",
  "PR_STATE=$(gh pr view $PR_NUMBER --json state --jq '.state' 2>/dev/null || echo \"UNKNOWN\")",
  "if [ \"$PR_STATE\" != \"OPEN\" ]; then EXIT_REASON=\"pr-closed\"; break; fi",
].join("\n");
