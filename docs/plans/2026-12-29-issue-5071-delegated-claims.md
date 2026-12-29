<!-- research-path: https://github.com/daniel-ospina/agent-infra/issues/5071#issuecomment-8180417066 -->
<!-- plan-review: cycles=1, status=clean, version=2.3.0 -->
# Preserve delegated T3 claim identities

**Goal:** Accept the delegated IDs in #5071 without allowing one thread to act for another.
**Team:** organisation-design-team
**Architecture:** Keep the existing host and commit fences. Each standalone consumer validates the same wire grammar. A single cross-consumer test matrix prevents drift without changing the deployment layout.

### Confirmed problem and alternatives

On 646c353f5, a synthetic list with an ordinary ID passes but adding the delegated example rejects both rows. The [research record](https://github.com/daniel-ospina/agent-infra/issues/5071#issuecomment-8180417066) includes the reproduction, sources and falsifier. The installed generator escapes the suffix. Decoding it collapses distinct owners, and allowing any percent also accepts truncated escapes. Keep the 1–200 ASCII character bound on the entire ID, including the three characters of each escape. Accept legacy characters and complete percent escapes with either hex case. Never decode or fold case.

### Integration Surface Map

| Surface | Observable check |
| --- | --- |
| Immediate claim and fleet read | Local bare Git origin, exact owner, scope, peer refusal and stale commit refusal |
| Publisher and persisted state | Synthetic list and show, restart, takeover, fenced cleanup, compare all refs and state bytes on refusal |

### Wiring

| Consumer | Behavior |
| --- | --- |
| `mcp-servers/orchestrator/server.py` | Validate explicit IDs and the environment fallback before passing positional arguments. |
| `scripts/orchestrator-harness/claims.sh` | Use one ID grammar during construction, adoption, renewal, release and orphan classification. |
| `tools/fleet/claim_lanes.py` | Recognize the entire non-PID owner and retain host scope. |
| `tools/fleet/t3_claim_sync.py` | Validate all list identities and persisted owner/key pairs before processing. Match the complete ID after the first host delimiter on adoption. |

### Task 1 — Claim lifecycle and snapshot integrity

**Tier:** standard · **Domain:** engineering · **Dependencies:** none

1. Reproduce with synthetic rows, the MCP tests and isolated Git repositories. Keep the refresh fixture's receipt reads local.
2. Update the validators together. Reject duplicate JSON fields, malformed or ambiguous list JSON, duplicate IDs and mismatched state owners before reconciliation. Preserve T3's separate diagnostic lines and existing show-failure behavior.
3. Run the claim suites and mutate each new refusal to verify the tests detect it.

### Review Scope Contract
**Class:** code

- R1 Valid IDs could be rejected or treated as PIDs → compare the shell, MCP, publisher and fleet reader on legacy IDs, escapes and the length boundary.
- R2 Two owners could collide → exercise literal colons, escaped colons, distinct escape case, same-owner adoption, renewal, stale generation and settlement.
- R3 An invalid snapshot could mint, renew or release claims → compare all refs and saved state before and after malformed lists and nested state.

**Threat classes:** (not adversarial) Input compatibility within the existing trust model.
**Out of scope:** Live inbox data, operational settings, host trust, lease policy, and unrelated defects.
**Acceptance:** All three checks pass with zero lost valid identities, cross-owner successes or writes from malformed snapshots.
