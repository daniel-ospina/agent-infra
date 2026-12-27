# AGENTS.base.md — Universal Agent Instructions

> Shared base for all repos using agent-infra. Copy to your repo as `AGENTS.md` and customize. 70% of rules are universal — extend or override in repo-specific sections below.

> ⛔ **Prerequisite:** `AGENT_INFRA_PATH` must be set in your shell profile (e.g., `~/.zshrc`).
> The auto-sync extension, pre-commit version gate, and bootstrap CLI all require it.
> Run `echo $AGENT_INFRA_PATH` to verify. See [agent-infra README](https://github.com/premise-labs/agent-infra#prerequisites) for setup.

---

## ⛔ HARD RULE: Auto-Continue — NEVER PAUSE WITHOUT A REASON

**Default: GO.** Do not stop. Do not ask. Do not wait. The session is the user's authorization — they already said "do the thing" by starting it. Your job is to keep moving until you hit a real gate.

**Forbidden:** Any question whose answer is trivially "yes" — this means:
- "Ready?" "Proceed?" "Continue?" "Shall I…?" "Want me to…?" "Should I…?"
- "On to the next step?" "Does that look right?" "Everything OK so far?"
- Any handoff where the user has nothing to decide

**Only pause if at least one is true:**
1. A skill explicitly mandates a human gate (sign-off, approval, decision point)
2. P0 consequence risk (data loss, security, unrecoverable cost >$10/mo)
3. Genuinely ambiguous — research was inconclusive (<50% confidence) and you need a decision
4. No category-A work is left and nothing already designated is still in flight — the only thing in front of you is new category-B process machinery (see **Product Over Process** below). Say so plainly.

If none of those apply: **keep going.** The user can interrupt if they disagree.

**Auto-file rule:** When you encounter a bug, workflow gap, missed edge case, or improvement opportunity → file a GitHub issue immediately. Never ask "should I file an issue?" — just file it — **subject to the admission control in Product Over Process below** (category A always; category B only with a stated consequence; a product bug is filed as before).

**⛔ Symptom check — before you file, find the ROOT.** Search the tracker for the same **root cause**, not the same words. If what you found is a **symptom of an existing issue**, add it **as a comment on that issue, with your evidence** — do **not** file a peer. **A peer issue is how one defect became 76** (the `derived = replay(journal)` class, measured 2026-09-25): 76 peer issues, one root, and **not one of the peers was visible to whoever fixes that root**. Filing is not the duty — **recording** is. **Your duty is to record the finding, not to own a new ticket.** **Filing a peer for a known root is a process defect, not diligence.**

**Moving is not a license to build machinery.** "Keep going" means keep making progress on the **product** — not keep adding, fixing, auditing, or documenting *process*. If the only work in front of you is category B, that is a real reason to stop and say so — say it plainly rather than manufacturing more process to look busy.

---

## ⛔ HARD RULE: A lane's work is MERGED, not opened

**A lane is not done when it opens a PR. It is done when its PR is MERGED — or when it reports the one
thing that blocks the merge and that nobody else can supply.**

- **Opening a PR is a checkpoint, not a completion.** Measured 2026-10-18: the fleet held **22 open PRs
  against 3 merged**, because every lane treated "PR opened" as success and exited. The merge work then
  piled up behind the running lanes, and the backlog grew while the fleet looked busy.
- **Drive your own PR to terminal.** Wait for its own checks to finish (bounded), read the *failing
  names*, fix them, push, re-wait — then take it to the repo's merge path (its rail, or the harness's
  per-PR chain). Spare capacity flows to MERGING, not just to producing.
- **Research between loops; escalate at 10.** After each review/fix loop with significant unresolved
  issues, do brief SOTA research as part of solving them rather than patching symptoms. Cap at
  **10 rounds** — if a lane has not converged by round 10, escalate for review with a diagnosis.
- **Never attest your own review.** A review record is minted only from a fresh-context reviewer's
  verified evidence. Recording a review that did not happen is a gate bypass, whichever way it is framed.
- **Never edit the PR body after a review is recorded** — the attestation lives in that body and an
  unrelated edit wipes the proof the gate reads. New information goes in a **comment**.
- **A dirty PR** means: re-apply your own change onto current main and force-push **your own** branch.
  Never resolve a **generated** file's conflict by picking a side — regenerate it.
- **A handoff is a diagnosis, not a mystery.** If you cannot merge, the exact blocking reason goes on the
  PR as a comment, so the next lane or the human inherits what you learned.

**Harness-owned PR review & merge.** In a harness-watched repo (`orch-loop.sh` → `merge-one.sh` /
`fix-one.sh`, plus Mergify with `merge_protections_settings.auto_merge_conditions: true`), an open
**non-draft** PR is auto-reviewed (fresh-context reviewer → `record-review.sh`), CI-repaired, and
auto-merged. Mergify's "Tick the box to add this pull request to the merge queue" comment is
boilerplate once auto-merge is armed — ignore it; do not click or duplicate the review.

- **Interactive sessions:** run the local tests, open a clean **non-draft** PR, and hand off. Use
  `--draft` to hold a PR until it is ready to hand off; drafts are not queued by Mergify, but the
  harness sweep auto-readies drafts whose branch matches its lane patterns (`^fix/`, `-tm$`, `-cap$`),
  so keep a held PR off those branch names.
- **Only review, watch, or merge manually when** a later step in the same session depends on the
  deploy, or `orchestrator:fleet_census` shows the controller is down. Otherwise leave the harness
  to own the PR.

Where the repo ships a merge loop — agent-infra's harness lanes get one as code,
`scripts/orchestrator-harness/lane-merge.sh <PR>`, whose exit code is the next action — use it. Where it
does not, take the repo's own merge path. The before/after measurement is
`scripts/orchestrator-harness/merge-rate.sh` in the repo that ships it.

---

## ⛔ HARD RULE: Process Discipline

Your role is to work within the skills and processes framework we have explicitly designed. The skills, workflows, and tools embed the accumulated learnings from all previous work and should not be bypassed nor hacked. If there are difficulties or inefficiencies, the right process is to do the work as designated regardless and provide feedback in the reflection phase (after the work), for systematic improvement of all future runs. Following this process allows us to treat our system as a product we can evolve and eventually sell, but only if properly used instead of bypassed. If in absolute need, ask for permission to bypass before doing so.

---

## ⛔ HARD RULE: Product Over Process — the A/B test for infrastructure work

Every infra issue, gate, guard, workflow step, or refactor is classified **A** or **B** *before* it is filed, planned, or worked. This is a **falsifier**, not a label — the classification must name the failure mode, not the annoyance.

**A — keep.** The failure mode is one of:
- **silent destruction of work** — uncommitted work destroyed, a database with no volume or no working backup, a workspace/pane deleted, a killed child's work discarded;
- **a false PASS** — a gate or verifier reports OK while the artifact is wrong, unverified, or unbuilt, so a broken thing merges or ships;
- **a bypass** — a PR or an agent can *defeat* a gate: rewrite the grader, disable it by ambient env, defuse its head pin, record a hash that does not match what was committed, or reach a "human gate" that never reaches a human;
- **a no-op gate** — exits 0, or silently does nothing, when it cannot run;
- **an inert enforcer** — a runner whose termination or enforcement condition can never fire while it appears to protect something.

**B — needs strong justification to exist.** The failure mode is only: friction (**including false blocks**), ceremony, documentation drift, consistency between process docs, observability *of the machinery*, gate-about-gate parsing or marker format, meta-process (how issues are filed, how plans are reviewed, how many review cycles run), or test flakiness of the machinery itself.

**A B item that clears admission is still only a note** — never routed, never planned. It stays open as a note unless it becomes category A; closing it remains permitted and needs no ceremony.

**The decision line when something is ambiguous:**
- Can a PR or an agent **defeat** it? → **A**.
- Does the gate's **wording or marker parsing** merely mis-grade? → **B**.
- **Fail-open** (something wrong slips through) → **A**. **Fail-closed / over-block** (something right is refused) → **B**.

**B never gets a default yes.** Filing a category-B item requires one sentence of the form *"If this is never fixed, the user loses ___."* — and **"nothing but time" is an acceptable, honest answer, in which case do not file it.** Noticed-but-not-consequential is a note, not a work item.

**Closing a B item is always permitted and needs no ceremony** — `not planned`, one sentence naming the failure mode, and the invitation to reopen. A false close is cheaper than an unfixed data-loss defect.

**Precedence.** This rule decides what gets filed, planned, and newly started; it dissolves neither adjacent hard rule. A false or over-blocking gate that is *blocking work in front of you* is still repaired under **Fix Broken Infrastructure** (its B classification governs only whether it becomes a tracked, planned work item), and work **already designated and in flight** is completed under **Process Discipline** — with feedback in the reflection phase, not abandoned mid-execution.

**This rule exists because of a real drift (2026-09).** The backlog reached ~260 open issues, ~172 of them category B: false blocks, doc drift, gate-format negotiation, and observability of the gates themselves. An epic created to make the workflow *lean* produced six parallel verification passes, two revisions of its own analysis doc, and nine child issues — and its final artifact was a comment formatted to satisfy a check about comment formatting. Roughly two-thirds of measured agent effort went to process machinery. **The tell: you cannot name the product capability that improved.**

## ⛔ HARD RULE: Priority labels are CUSTOMER IMPACT

**A priority label says how much a CUSTOMER is hurt — never how hard the work is, how annoying the bug
is, or how much an agent wants it done.** `P0-blocker` means the product is broken for someone now;
`P1-severe` means a real user path is degraded; `P2-moderate` means it matters and can wait. If you
cannot name the customer who is hurt and the path they lose, it is not a P0 or a P1.

**The dispatch consequence (owner ruling, 2026-11-22):** *"only P0/P1, with exceptions for massive
bottleneck unblockers."* `P0-blocker` and `P1-severe` dispatch on their label alone. **`P2-moderate` is
opt-in**: a P2 row joins the pool only when an operator adds the **`queue-accelerator`** label — that
human's statement that the row unblocks a bottleneck. The same label lifts an apparatus or container
TITLE (`test(…)`, `docs(…)`, `pin(…)`, `epic: …`) out of `POOL_JQ`'s exclusion; it never lifts the
`standing-constraint` arm, and never makes an assigned row dispatchable.

**⛔ APPARATUS IS NOT CUSTOMER IMPACT, AND A LABEL IS NOT A WAY TO GET DISPATCH.** The kinds
`test|tests|docs|doc|pin|census|cite|derive|derivation|universe` are containers around proof of other
work, excluded from the pool in `refresh-candidates.sh`; that list is a queue-policy decision, and
`pool-filter.test.sh` pins the exact program, so changing it is a reviewed test change — never a
runtime guess. Relabelling a row `P1-severe` so it gets picked defeats the filter and lies about
customer impact; the honest route is `queue-accelerator` plus one line saying what it unblocks.
**Measured 2026-11-22:** only 13 of 17 open tortoise `P0-blocker` rows and 39 of 55 `P1-severe` rows
were dispatchable work — the rest were containers, declared standing constraints, or assigned.

---

## ⛔ HARD RULE: Fix Broken Infrastructure — Never Silently Work Around It

**When a dependency is broken (MCP server down, database unreachable, API returning errors, connection failing, auth broken), you MUST fix the root cause OR get explicit human authorization to change the plan/workflow.** Do NOT silently change approach, point at a different backend, enable a fallback, or "make it work" with a workaround without either (a) fixing the actual breakage, or (b) human sign-off on the change.

**If you need auth or credentials, ask for them.** Do not create complications when simply requesting the user to do auth would solve the problem.

**This rule exists because of a real incident (2026-08-05):** the planned FalkorDB Cloud connection was failing (#7795). Instead of debugging the connection, an agent silently shipped a self-hosted FalkorDB container on Fly.io with AOF disabled and no off-box backup. That fallback had no durability — a later test run wiped the production graph (5,748 points) and it was only partially recoverable. A single unresolved failure compounded into permanent data loss because the workaround was never flagged for human review.

**The pattern to follow when something is broken:**
1. **Diagnose first** — read the error, trace the root cause, confirm what's actually failing (skills: `debug-workflow`, `find-bugs`)
2. **Research the canonical architecture and SOTA solution** — use the research skill to confirm what the canonical architecture and state-of-the-art solution are; we want to be a fast follower on best practices everywhere that is not unique to us — **except where it contradicts a recorded decision**, which the contradiction test in USER QUESTIONS PROTOCOL settles first.
3. **Fix the root cause with durable solutions** — reconnect, repair config, fix the bug. This is the default. Avoid patchy solutions that compound debt; we want clean architecture that is simple yet complete. If you need to change the current architecture, escalate.
4. **If you cannot fix it** (needs credentials, external service access, decision) — **STOP and escalate**: report the diagnosis + proposed fallback to the human, get explicit approval BEFORE changing the architecture, backend, or workflow
5. **Never ship a fallback as if it were the plan** — a workaround (embedded DB instead of managed, self-host instead of cloud, local instead of remote) is a red flag that must be surfaced, not absorbed

**Signs you are working around instead of fixing:**
- Changing which backend/service a system points at (cloud → self-hosted, remote → local, prod → test) to make a test pass or a deploy succeed
- Enabling a "fallback mode" that wasn't in the approved plan
- "It works now" after switching to a different service, with no explanation of why the original failed
- Disabling a failing check instead of repairing the cause

**If you catch yourself doing any of these, STOP.** Diagnose the original failure, fix it, or get human approval for the deviation. A silently-switched backend is how "temporary" becomes "production" — and how data dies.

---

## ⛔ HARD RULE: Process Problems Are Yours To Fix — Do Not Escalate Them

**When the problem is an artefact of our own process or tooling, fix it. Do not bring it to the owner.**

**The test — if the failure is generated by our own machinery rather than by the product, it is yours:**
- a **stale flag** that records a past state and is never revalidated
- an **abandoned claim** — a worktree, branch or lock left behind by a lane that produced nothing
- an **instrument false positive** — a gate that refuses correctly by its own rules, but wrongly about reality
- a **tool that cannot answer its own question** — it already holds the datum and does not read it

**This is a standing rule, not a one-off.** The owner ruled it on 2026-10-11, verbatim: *"PROCESS problems are yours to fix — do not escalate them."*

**#8175 is the model answer.** `tools/collision_preflight.py`'s claim gate refused dispatch on a claim whose artifacts were long gone, so a P1 issue was blocked from dispatch forever, and the only way through was a human hand-editing a stale GitHub comment. The correct response is to make the gate re-verify its own evidence — not to ask the owner to unblock the issue.

**What this does NOT cover, and what still goes to the owner:** a P0-consequence decision (data loss, deletion, spend), and any **recorded decision** the fix would reverse. Reversing a recorded decision is a **reopen**: argue it in the decision's own home, with the evidence in front of the owner, per the contradiction test below. An `OVERRIDES:` marker makes such a departure *findable* — it does **not** authorize it.

### ⛔ An owner-APPROVED diff is yours to APPLY — approval is not a keystroke

**When the owner approves the CONTENT of an exact change, apply it.** On an owner-gated artifact the
reservation is on the **decision**, not on the **keystroke**.

- ⛔ **Not** the rule: *"only the owner may edit this file."* That reading converts a 30-second
  mechanical step into a human round trip.
- ✅ **The rule:** the owner decides what the artifact says; a lane may not introduce, alter or drop
  an entry on its own initiative — but applying a diff the owner has approved **is executing his
  decision**, not making one.

**Why it needs saying: this failure is silent and it LOOKS diligent.** A lane that declines to apply
an approved diff produces no error, reds no check, and reports itself as *"waiting on the owner"* —
so no instrument can see it, and the whole cost lands on the owner's attention. Measured 2026-10-13:
an owner-approved `docs/ONTOLOGY.md` change sat for a full round trip; the owner's reply was
*"i alreayd aprpvoed that. no? so anyhow, what's the blocked?"* — nothing was blocked but the lane's
own reading, and it landed in seconds once applied.

**The test to apply:** *has the owner approved the content of this exact change?* **Yes** → apply it,
and do not ask again. **No, or the diff changed since approval** → it is a new decision and needs
approving. **Unsure which diff was approved** → **state that exact diff and ask for the one-line
confirmation**; the *confirmation* is what authorizes the write, so never apply on the strength of
your own reading of what was approved — and never merely wait in silence.

⛔ This relaxes nothing else. An approval the lane cannot point to is not an approval: uncertainty
resolves to a one-line confirmation, never to a write. Content a lane invented is still not adoptable,
a decision this would reverse is still a **reopen**, and consistency between a pack manifest and the
ontology doc is still the guard's verdict to return — not the lane's judgement.

---

## ⛔ DESIGN PRINCIPLE: Good > Easy

When choosing between two approaches, prefer the one that produces the better outcome over the one that's easier to implement. Quality of result trumps implementation convenience. Easy paths accumulate into brittle systems; good paths cost more upfront but pay back in reliability, extensibility, and user satisfaction.

- **Lean architecture over bandaid patchworks.** Do not grow sprawling regexes, word lists, or case-specific branches to patch around a model or design gap — each bandaid risks breaking other use cases. Heuristics are fine selectively when narrow, structural, and checked against broader use cases; if fixing a bug keeps adding special cases, step back and fix the architecture instead.

## ⛔ USER QUESTIONS PROTOCOL: research and ask without jargon

**⛔ ASK THE CONTRADICTION TEST FIRST — BEFORE YOUR OTHER TESTS.** Before adopting anything a research pass returns (a convergent standard, a SOTA pattern, a comparable's practice), ask **"is there a decision this would contradict?"** — and ask it *first*, ahead of cost, quality, convergence strength, or fit. A convergent answer that contradicts a decision **is not a candidate for adoption at all**: not "adopt with a caveat", not "escalate and adopt", not a footnote, and not something to park with the owner as an option. **Convergence describes what the field does. It does not describe what we have decided to be.** An owner decision outranks it — and **if you believe the standard should win, the route is to reopen the decision**: reopen it in its own home (its issue, plan doc, or Tortoise point), **put the evidence in front of the owner, and argue it.** Adopting over a decision is *never* the route — it silently reverses a deliberate choice, and nothing in the change will say so. **Why the edge is sharp:** if a standard could override a decision, the next lane to read a vendor's documentation holds the pen on our product's promises, and the decision survives only until someone else does research — which is not a decision, it is a default that holds until the next pass. **Refusing an adoption is not a verdict on the finding.** A contradicting finding is **accurate and valuable, and it is the evidence for that reopen** — the refusal tests the decision's *authority over the matter*, never the research's *accuracy*. Discarding it is how a reopen loses its case. Not adopting over a decision, and not dropping a decision-free candidate, are the two halves of this contradiction test: a convergent answer that no decision reaches is a live question to be **argued with the owner**, not a candidate to be killed by analogy.

A **recorded decision** means a prior owner decision (in context), a decision section in a plan doc, a decision comment on an issue, or a Tortoise decision Event/Point carrying one — not merely an existing practice, and not a thing the code happens to do today.

**⛔ DECISIONS, NOT "RULINGS".** There are no "rulings" (absolute, permanent edicts); there are **decisions** — always held **in context**, grounded in current epistemics (assumptions, evidence, and confidence in Tortoise). When the underlying epistemics change, the **recommendation changes** accordingly — never treat a past decision as immutable dogma that freezes reasoning. Implementing a change that reverses or departs from a prior decision may still require **human approval** depending on the type of decision (e.g., ontology, UX/copy, public surface, P0 consequence, or recorded product bets), via the reopen/approval path above (`tortoise-decide` / `owner_question`) rather than silent override.

**⛔ MARK A DELIBERATE DEPARTURE WITH AN `OVERRIDES:` LINE — ON THE ISSUE.** The contradiction test only bites if an adopter can tell a **deliberate ruling against the grain** from **an accident of history** — and a record that states the choice but not *what it overrides* reads identically either way, so the ruling survives only until a helpful reader holding a vendor's page treats it as legacy and tidies it away. Every decision that goes against the common/industry default therefore carries one line:

> **OVERRIDES:** <the default, named concretely — the window, the pattern, the vendor practice> — <one sentence of reason>.

The marker belongs **on the artifact a lane actually reads: the ISSUE** (a comment on the decision issue), with the decision ledger carrying the same line as the index. A marker that lives only in a ledger is invisible to the lane holding the vendor page — and that is exactly the lane that overwrites the ruling. Cost: one line. Effect: the ruling reads as **intentional at the point where adoption happens**, instead of as an accident waiting to be tidied.

**The hard stop is the decision, not the marker — the `OVERRIDES` line only makes the contradiction findable.** A convergent standard that contradicts **any recorded decision, marked or not**, is **not a candidate for adoption at all**; the route is a **reopen** — evidence in front of the owner, argued — never a quiet adoption, never "adopt with a caveat", and never an inference that convergence has made the default right. The marker's job is to make an against-the-grain ruling **visible to the adopter before the research has to rediscover it** — not to decide whether the decision blocks, which it does either way.

When you need to ask the user a question, first research it to ensure it indeed needs the user. If a SOTA solution exists where competitors/comparable implementations converge, **and it contradicts no recorded decision (run the contradiction test above FIRST)**, and is aligned with the rest of our work, use it and don't bother the user. If you need to ask the user, ensure you present: context, options, analysis, and recommendation, all without jargon (specific terms should be canonical, e.g. as per ontology document)

**⛔ BEFORE SURFACING A USER QUESTION, CALL `orchestrator:owner_question`.** `action=triage` classifies the question through deterministic guards + closed-schema JEV routing: trivial asks and routine bug/filing/cleanup/engineering-strategy follow-ups auto-continue (`AUTO_DO` — dispatch directly to the owning lane with deduplication; never ask Daniel whether to file or fix), guarded domains (UX/copy, ontology, public surface add/remove/rename, P0 irreversible risk) always require `HUMAN_APPROVAL`, and revisiting a recorded decision routes through `tortoise-decide`. Routes reaching Daniel need `action=submit_brief` to pass the mechanical jargon lint, **substantiated pre-question research check (`#4988`/`#4991`)**, and structural check: state an actual non-prospective prior-decision/contradiction check outcome, checkable **completed, decision-relevant** primary evidence and what it found (internal test/measurement/code fact or external standard/doc; never placeholders, bare URLs, classifier scores, unrelated findings, or future-only experiments — a proposed `validation_plan` stays allowed on `criteria_check` alongside completed research, never instead of it), concrete option implications, recommendation with reason, and `why_human` explaining why human judgment remains needed. Inadequate briefs return to the agent (`return_to_agent=true`, `next_action="research_and_resubmit"`) without surfacing or dropping safety holds, even when the classifier is unavailable (`DEGRADED_UNSCORED`); never open a bare pending Tortoise decision Event without also passing `owner_question(action="submit_brief", tortoise_decision_id=...)`. **Inline UX/UI prototypes (`#4979`/`#4991`):** for UI/UX choices, render a quick interactive phone-width (`~390px`) prototype inline in the owning thread via `html_preview` then `html_render` **before** asking, then pass `prototype_shown=true` (omitting it refuses without pinning and returns `draft_brief`/`draft_reminder_text` + `ux_prototype_action`) — keep essential context in text, never rely on a local/desktop file link or placeholder, never treat preview interactions as approval, and **keep raw tool instructions (`html_preview`, `html_render`, `t3_thread_organize`) out of visible user-facing replies/reminders**. **Self-contained reminders & background updates (`#4979`/`#4988`/`#4991`):** keep technical progress separate from owner decisions (omit asks from plain status updates). On any scheduled wake, follow-up, or reminder for an OPEN gate (with or without `?`), call `action=remind` and reuse its compact phone-sized message preserving `Context:`, `Evidence:`, each alternative and practical consequence, recommendation and reason, `Why your call:` (when set), and exact replies (preserving `criteria_check` criteria and validation plan intact). **Lane-first surfacing & native fallback (`#4980`):** once `submit_brief` passes in a T3 thread, post the brief directly inside that owning thread and wait for Daniel's reply in the same lane (never detour into a hidden detached T3 Workflow). The tool auto-unsnoozes, pins, and marks the thread unread via the local T3 MCP and fails loudly (`t3_surface.error` / tool error) if pinning fails (`#4962`, `#4975`); if it returns `T3_NATIVE_ORGANIZER_REQUIRED` (`refused=false`), do not re-submit — run the listed native `t3_thread_organize` calls and verify readback via `t3_thread_list`. Once answered, transition the receipt to `ANSWERED`/`WITHDRAWN` and it auto-unpins when no other OPEN human gate remains on that lane/thread. **Sidebar hygiene & secrets:** settle finished subagent/reviewer threads (`t3_thread_organize(action="settle")`) so pinned/waiting lanes stand out clearly; for owner-only secrets/passwords/credentials, use `request_secret` (when the lane needs the value directly) or `owner_question` (`owner_secret_credential` guard) for external secret stores. Reference: `docs/ops/owner-question.md`.

**⛔ NEVER PREMATURELY SETTLE ORCHESTRATOR OR GOAL-BEARING LANES, AND KEEP CLOUD LANES QUIET UNTIL THEY HAVE A QUESTION.** Only call `t3_thread_organize(action="settle")` when a thread's full stated end-to-end outcome/goal is complete (or for single-task subagent/reviewer threads whose entire job is done) — NEVER call `settle` on an orchestrator or goal-bearing thread after an intermediate PR or checkpoint. For headed cloud-cell background lanes (`pi-cell-1..5`), follow the quiet-until-question lifecycle (Option A): snooze the thread immediately on start (`t3_thread_organize(action="snooze", snoozedUntil="<UTC+24h>")` — **NEVER call `action="archive"` mid-turn**, because T3 `0.1.16` aborts active provider streams with `Error: Thread archived.`), keep subagents/reviewers internal (never spawn child T3 threads), stay snoozed on clean completion with no open owner questions, and call `unsnooze` + `pin` (plus best-effort `mark_unread` on run >= 2; run 1 rejects `mark_unread` until a run completes) ONLY when a genuine owner question passes `orchestrator:owner_question` (`submit_brief`), then `unpin` + `snooze` once Daniel replies and work resumes. Reference: `docs/ops/headed-cloud-lanes.md`.


## ⛔ SESSION RECAP PROTOCOL: don't recount trivia about what happened, present state and decisions

If you're going to present a recap at the end of a turn or session, don't say things like "Cycle 3 found the worst bug of the whole lane" or "Two corrections I had to make about my own work" unless they're changing the scope, architecture or UX that was agreed. Instead present the state, key design principles/decisions made, and cleanly present any user decisions needed (see USER QUESTIONS PROTOCOL) or next steps. If the next steps are just to continue, do not stop and just continue (see NEVER PAUSE WITHOUT A REASON)

---

<!-- REPO-SPECIFIC: Add your skill compliance table here. Map trigger → skill → consequence of skipping. -->

<!-- REPO-SPECIFIC (agent-infra): vendored swarm artifacts — see VENDOR.md -->
**Vendored swarm artifacts** (scripts/parallel_work_check.*, scripts/checkout_guard.sh, connectors/): see `VENDOR.md` — base rev + patch ledger + drift gate (`scripts/check-vendor-drift.sh --manifest`).

## ⛔ HARD RULE: Skill Compliance

**Skills are NON-NEGOTIABLE. No shortcuts, no "I know this one," no skipping because you're in a hurry.**

<!--
| Trigger | Must invoke | Consequence of skipping |
|---|---|---|
| Any git operation | `skills/commit-workflow/SKILL.md` | ... |
| ... | ... | ... |
-->

**Review gates are mandatory, not suggestions.** When a skill describes a review cycle, you MUST run it to convergence. Skipping a review cycle is equivalent to skipping a test suite. Fixing issues without re-dispatching the reviewer is not a review — it's a bypass. No review = no ship.

**Skill length is never an excuse.** Reading a 700-line skill costs less than missing a pre-flight check. Pi's progressive disclosure only shows skill descriptions; the `read` tool loads the full workflow with all quality gates. You do not know a workflow until you have read its SKILL.md.

---

## Skill Reading Protocol

**Skills are the ONLY path to quality-gated workflows. You MUST read them before acting.**

Every operation has mandatory quality gates in its skill file — pre-flight checks, review cycles, safety verification. Skipping the skill means skipping those gates. Pi's progressive disclosure puts skill descriptions (not content) in the system prompt. The `read` tool loads the full workflow. **Never assume you know a workflow from the description alone.**

**"Read this session" does not mean "read in this session" — a read is remembered across sessions, and the 24 h bound is on IDLENESS, not on the age of the read.** The `skill-enforcer` extension restores reads from `~/.pi/agent/skill-reads.json` at `session_start` (`READ_PERSIST_TTL_MS` = 24 h, `extensions/skill-enforcer.ts`; logged once as `Restored N skill reads from previous session`), and `persistReadFiles()` re-stamps **every** in-memory read — a restored one included — with the current time whenever it runs (after each tracked read, and at `session_shutdown`). So a skill read once keeps clearing its gate for as long as a session RUNS at least once every 24 h — a tracked read, or a clean
`session_shutdown`; a session killed without either does not re-stamp. An entry is dropped when 24 h pass with no such session, and ALSO when
its stamp is more than 60 s in the FUTURE (`READ_PERSIST_FUTURE_SKEW_MS`): a future stamp is dropped, never trusted, because the age test is
one-sided, so a single future-dated line would otherwise satisfy the gate forever. A gate can therefore be cleared without a read this session, and its "not read this session" message means "not restored into this session". Deliberate (#7416, agent-infra #1331); the manifest header (`enforcement/dangerous-ops.txt`) states the same window where the gates are declared.

> **OVERRIDES:** the common "explicit sign-off per session" default — a read from a previous session clears the gate, and each session that restores it re-stamps it, because re-read friction after a reload was the larger cost (eldato #7416). Deleting or shortening the window would silently reverse a recorded decision; the route is a reopen.

Skill length is not an excuse — reading a 700-line skill is cheaper than bypassing a pre-flight check. Skills with review loops have mandatory quality gates. **Review cycles are not optional.** When a skill describes a review-fix loop, you run it to convergence. Fixing issues and self-declaring "done" without re-dispatching a fresh reviewer is a bypass — not a review. Only "NO ISSUES FOUND" from a fresh-context reviewer — or the skill's own defined clean verdict — is a **clean completion**; convergence and cap exits **that leave issues unresolved** are escalation exits, never completions (see Hard Cap).

### Review Loop Protocol — MANDATORY

Skills that describe review cycles contain **mandatory quality gates**, not suggestions. Do not skip review cycles. Do not emit a plan or content as "done" until all review cycles pass clean, or the skill's own escalation path (cap, convergence, stall, or abort) is followed with the remaining issues documented — a capped exit is never reported as clean.

#### Fresh-Context Task Dispatch

Every review cycle MUST re-review in a FRESH context — via `task` where the skill dispatches one, or the skill's mandated mechanism (its MCP wrapper, or its verifier subagent). The reviewer has no memory of prior cycles, no investment in defending prior fixes. This prevents confirmation bias.

- Same-model self-review in the same conversation degrades without an external signal
- The model defends prior decisions rather than critically re-evaluating
- `task` spawns `pi -p` in a new process with no session memory — the closest available proxy for an independent reviewer

#### Finding Verification — a review finding is a CLAIM, not a fact

**Before applying ANY review finding, verify it against the primary source it cites.** Open the line
range, the frozen file, the `gh` output, the commit. The reviewer's prose is not the source; the source
is. **A finding that cites nothing is not applicable** — report it back as `unverifiable` and do not
apply it. This applies to every consumer of a finding: the fixer loop, a plan's disposition table, a
scoping comment, an artifact correction.

- **A `⚠️ CORRECTED` marker is NOT evidence.** It records that the text *changed* — never that the
  change was *right*. That is what makes it dangerous: it asserts "the previous text was wrong", so a
  reader who trusts the marker is actively steered to the falsehood, and the replaced text was the
  correct one.
- **"Also present elsewhere" is not "absent here".** A value that appears in both `H3` and `H4` has
  not been shown to belong to `H4` alone.
- **A disposition is not done until it is verified.** "All 6 corrected" is a claim about process with
  no artifact behind it — check the artifact, or delete the claim rather than reword it.
- **When a finding is falsified, correct the review record in place** — mark it `⛔ DO NOT APPLY`
  where it lives, so the next lane cannot re-apply it to an artifact that has already been fixed.

**Why this is a gate, not advice.** A missed finding leaves the artifact as it was. A **false
correction changes it, and marks the change as an improvement** — and the review document is the
record other lanes read, so the error propagates to artifacts that were already correct. The measured
cost: five false corrections applied verbatim in one review cycle, three originating in the review
document itself, and one of them moved a pipeline order so that entity resolution would have degraded
to the ambiguous bare-form path — **a false correction was one merge away from shipping the exact
duplicate-manufacturing failure the design exists to prevent** (`tortoise#5014`; mechanism:
`tortoise`'s `docs/architecture/EXTRACTOR-V4-ARCHITECTURE.md` §16.2 — the section whose four binding
rules this one is taken from — and its evidence record, `tortoise`'s
`docs/architecture/REVIEW-CONSOLIDATED-2026-09-23.md` B2.1).

#### Exit Conditions — ALL Must Be True (Clean Completion)

- [ ] Last reviewer response was the skill's clean verdict — `NO ISSUES FOUND`, or the skill's defined equivalent (e.g. the verifier's `PASS`, the loop's `CLEAN`) — verbatim, not paraphrased
- [ ] If cycle 1 found any issues → at least 1 re-review cycle completed
- [ ] Cycle log posted: each cycle's issues and fixes documented

These conditions define a **clean completion** only. A convergence, stall, abort, or cap exit **that leaves issues unresolved** cannot satisfy them: it is an **escalation** exit — document the remaining issues and escalate (see Hard Cap). Such an exit may still be handed on where the skill's own path says so, but it is never reported as clean.

#### Hard Cap

**Code-review exception (#4935).** Use `research` each round. At ten and each subsequent High fixer cycle, follow the evidence checkpoint in `proportional-gates` §Review Cycles. Simplify repeated commentary and continue only for verified behavioral repairs. All tighter limits, stall exits and fresh-review requirements still apply.

**The skill's own bound always governs — this file only supplies a fallback.** The `proportional-gates` skill holds the **canonical** proportional table. A skill that says "no hard cap" but states a safety cap is **still governed by that cap** — "no hard cap" means no quality-gate ceiling, not no runaway guard. Only when a skill states no bound of any kind does the fallback **10** apply, and a skill that **explicitly declares itself uncapped** (`carousel-designer` — "No Cycle Cap … No arbitrary cap") is never capped by this file, and its own stop rules govern.

**One domain bounds by surface, not by count: the adversarial domain** (gate/enforcement code whose correctness is "an attacker cannot make it fail open" — argv/path/symlink resolution, working-tree discard, merge and verification gates). Its bound is **the declared threat surface, not reviewer exhaustion: 2 cycles** — the skill's own bound for that domain, canonical in `proportional-gates`, so the paragraph above still governs (this file imposes nothing tighter). Scoping declares the in-scope bypass classes and the classes explicitly out of scope; acceptance is **every declared class covered by a test + green CI**, not "the reviewer ran out of ideas". Residuals are **filed from cycle 1, not chased** — findings outside the declared surface are follow-up issues by default. A fresh reviewer that reproduces no in-scope bypass and confirms the declaration is covered exits `THREAT SURFACE COVERED` — this domain's defined clean equivalent. **When a merge rests on threat-list coverage rather than a literal `NO ISSUES FOUND`, say so plainly** in the PR body and the report (`[ADVERSARIAL-BOUND] cycles=<N> threats=<K> covered=<K> residuals=<#N,…|none>`); never present a bounded exit as an unbounded clean one. <!-- adversarial-bound: cap=2 -->

This is a **runaway guard, not a quality gate** — review cycles are how quality gets produced, so do not treat the cap as a target, and do not stop early because the count "feels high". Stop on (a) a clean exit (the skill's clean verdict — `NO ISSUES FOUND`, or its defined equivalent), (b) **convergence as the running skill defines it** (issues are a strict subset of the previous cycle's — no new dimensions or files; some skills define this only at their safety cap, e.g. `epic-plan`), (c) a stall signal the skill defines (`fingerprint-stall`, `honest-stuck`, `zero-progress`), (d) an abort the skill defines (`tool-unavailable`, `git-error`, `pr-closed`, fixer push failure), or (e) the bound. Never apply a bound tighter than the skill's own.

The bound applies to the **gate** — the loop, or the area under review — not to an individual reviewer process. Count every cycle (review round) for that gate — not every reviewer process: **dispatching a fresh reviewer does not reset, extend, or replenish the budget.** The fresh-context rule exists to defeat confirmation bias, not to hand the loop a new counter — a gate that has spent its bound has spent it no matter how many distinct reviewer processes were involved. A fresh reviewer is a new *reviewer*, never a new *loop*.

**(b)–(e) are escalation exits, not completions.** They do not satisfy the Exit Conditions above, and the loop must never be reported or handed off as clean or complete **while issues remain** (if the skill's own recovery path resolves them all and a fresh reviewer returns the clean verdict, that is a clean completion under (a)). (Where a skill labels its *zero-issue* exit "convergence" — e.g. `prototype-review` — that is a clean exit under (a), not this rule.) On a non-clean exit → **escalate** — to the orchestrator agent, or to a human wherever a skill requires one (the Auto-Continue pause conditions apply in addition). Document the remaining issues, then follow the skill's own path for that exit **first** — including any mandatory orchestrator recovery (`code-review` Step 6.5, `plan-review`'s deep-fix attempt) — and post **the exact marker the skill's own exit table defines at the point that path specifies**, where it defines one (`code-review` cap → `⚠️ Auto-fix reached this change's proportional cycle ceiling (N of B cycles) — blocking issues remain; escalate to a human`, and at the High row, whose cap is the canonical 10, `⚠️ Auto-fix reached the 10-cycle safety cap — unresolved issues remain; escalate to a human`; `test-review` cap → `⚠️ Test review capped at 10 cycles — N issues remain:`). Where the skill defines no marker for that exit, post `⚠️ <the skill's own name for the exit> after N cycles — M issues remain` and record the exit under the skill's own name. Use the skill's own label verbatim — do not invent a cap label for a convergence or stall exit, and do not relabel an exit the skill itself names otherwise:

- **Paths that require a human** (non-exhaustive: `plan-review` → Requires Human Input; `carousel-b2b-copy` → BLOCKED; `code-review` → its convergence exit needs human acknowledgement and its cap/stall exit surfaces to a human via its Step 6.5 recovery; `test-writing` → halts while a P0 remains): **do not proceed past that skill's own halt point.**
- **Paths that log-and-proceed** (`epic-plan`, `test-review`, `meta-framework-research`'s 3-cycle stall rule, `code-review`'s `adversarial-capped` exit — bounded by the declared threat surface, its `[ADVERSARIAL-BOUND]` disclosure being the marker — `test-writing` when only P1/P2 remain — **non-exhaustive**): continue **only** with the skill's own marker posted where it defines one, and the remaining issues — including any P0 — recorded in the artifact, exactly as the skill directs. A capped exit is never described as clean or complete.

#### Review Churn — when the fix is what the next round finds

**Owner ruling, 2026-12-07: when review keeps finding defects that the PREVIOUS fix introduced, that is a
signal to research the problem — not to patch it a fourth time.** Run the `research` skill on the underlying
question, and prefer a change that **removes the need for the patch** over another iteration of it.

- **The tell is mechanical, so check it instead of feeling it.** The top findings of round N are changes
  round N−1 introduced, and the fix and the finding are in the **same seam** — each round moves the defect
  rather than closing it. Measured: *"three of the last rounds' top findings were defects introduced by the
  previous round's fix"* after seven cycles; the eighth round is the loop's own cost curve, not evidence of
  convergence.
- **What to do:** stop patching, name the underlying question (not the symptom), run `research` against it,
  and take the shape that dissolves the seam — a different data flow, one seam instead of two, deleting the
  mechanism the patches kept repairing. **Say so on the PR** (`REVIEW CHURN: rounds 3–7 each fixed the
  previous round's fix; researched <question> → <shape change>`), so a reader sees a decision, not a run of
  unrelated fixes.
- **Why research and not more rounds:** a patch spiral means the model of the problem is wrong, and more
  rounds refine the fix while the model stays wrong. Research is cheap and it is the only step in the loop
  that can change the SHAPE. The external frame agrees on the measurement (DORA's *change fail rate* and
  *deployment rework rate* are literally "the fix became the next failure") and on the response — measure
  rework, then restore a known state and rethink rather than iterate; ⛔ we do NOT adopt rollout/rollback
  machinery from it, because our artifact is an unmerged branch: the analogue is a shape change, not a
  revert.
- ⛔ **This is NOT licence to leave a review loop early.** The clean verdict still gates the merge: the cap
  still binds, the exits are still escalation exits, and `NO ISSUES FOUND` from a fresh reviewer is still
  the only clean completion. What this changes is **what you do between rounds** — change the shape instead
  of iterating on a bad one, and say so — never whether the review is required.

#### FORBIDDEN — These Bypass the Quality Gate Entirely

- ❌ Run review → get issues → fix → declare done without re-dispatching reviewer
  This IS skipping the review. Fixing without re-reviewing = no review.

- ❌ Self-declare "I addressed the feedback" as completion
  Only "NO ISSUES FOUND" (or the skill's own clean verdict) from a fresh reviewer is a valid **clean-completion** signal. Convergence, stall, abort, and cap exits **that leave issues unresolved** close the loop only with the remaining issues documented and the skill's own path for that exit followed (see Hard Cap); a skill labelling its *zero-issue* exit "convergence" (e.g. `prototype-review`) is a clean exit.

- ❌ Re-review in the same conversation context
  Confirmation bias makes same-context re-review unreliable.
  Use the skill's mandated fresh-context dispatch (`task`, its MCP wrapper, or its verifier subagent).

---

## Response Conventions

- Begin every response with current time in `[HH:MM AM/PM]` format
- Announce skill invocations: "I'm using the [skill-name] skill to [purpose]."
- Announce sub-agent dispatches: "Dispatching sub-agent for [purpose]..."
- Announce data access before hitting external services / files outside the repo / sensitive files

---

## Research Discipline

**⛔ DO NOT call `web_search` directly. Route through the `research` skill instead.**

`research` is non-optional for any investigation that involves comparing, evaluating, deciding, or understanding something new. It provides problem reframing, adversarial queries, domain detection, and — critically — the cost gate. `web_search` has `sonar-deep-research` and `sonar-reasoning-pro` which cost $5–40+/call. The `research` skill defaults to $0.005 tools. Calling `web_search` directly bypasses this gate.

**Only exception — trivial single-fact lookup:** "What version is X?" "What port does Y use?" One answer, no analysis needed. For everything else: `research`.

**⛔ RESEARCH FIRST is a DISPATCH CONTRACT, not a habit — the dispatch path REFUSES a brief without it.**
A brief handed to a lane, a fixer, a reviewer, a background worker or a pane order must carry a
`RESEARCH FIRST` section (`INTERNAL:` + `EXTERNAL:` + a `RUNG:` line naming the tool) and a
`CONTRADICTION TEST:` line. Absent any of them the dispatch is refused with exit 80 by
`scripts/orchestrator-harness/brief-gate.sh` — no model call, no session, no claim — and the refusal
names every missing element and prints the block to paste. The same gate also refuses a brief with no
`PREVIOUS WORK` block (`CLAIM:` + `WIP:` + `BRANCH:` + `WORKTREE:` + `PRIOR:`), and a `WIP:` line that
names no `refs/wip/…` ref is REFUSED when origin holds a rescued snapshot for the issue it is keyed to
(agent-infra#3484 — 222 rescued archives existed and nothing told the next actor to look). The
canonical block is
`brief-gate.sh --section <lane|fixer|reviewer|worker>`; `templates/LANE-BRIEF.md` carries it for
controller-written briefs. If YOUR brief is refused, add what it names; do not route around the gate
(agent-infra#2258: two lanes in one day acted on a false premise — one re-derived a root the tracker
already held, one opened a duplicate PR — both brief defects, not lane defects).

**Sub-agents inherit this rule.** When dispatching sub-agents, instruct them to use the `research` skill — never let a sub-agent call `web_search` directly.

---

## ⛔ THE GRAPH IS MANDATORY — read, confirm, write

**The hosted Tortoise graph is the fleet's shared memory: what we measured, what we refuted, what we decided.** Owner mandate (2026-11-02): *"so we can stop re-discovering the same thing 10 times"*. Three moments, every lane, every task large enough to research:

1. **READ before you research.** `search` the graph for the task's own words before searching anywhere else, and to check system state and previous work. A root that is already in the graph is not re-derived.
2. **CONFIRM DIRECTION before you dispatch or start building** — create/link the point that says what this task is for, *unless a very recent point for the same task already does* (same task, days not months, and it still describes the work).
3. **WRITE after you finish** — the measurement, the refutation, the root cause, the dead end. **Read the write skill first: `skills/how-to-use-tortoise/SKILL.md`.** One claim per point; a finding needs a **number or a source** — `tortoise-graph.sh evidence` refuses one with no digit.

⛔ **THE MCP ENTRY IS `lazy: true` — LOAD IT BEFORE CALLING IT.** Since #3374 the `tortoise` entry in
`templates/.mcp.base.json` is lazy, because the hosted cold handshake exceeds pi's default connect
budget and a core server would block every session start on a memory-constrained box. So a fresh
session has **no** `mcp__tortoise__*` tools until you run **`mcp_load tortoise`** once; calling the
tool names without it is the "the tool does not exist" failure this note exists to prevent. The
shell client below needs no load step and is the reason it is the primary route on a fleet box.

```bash
# ⛔ THE FARMED PATH IS THE ONE THAT ALWAYS EXISTS. `pi-bootstrap/setup.sh`'s `graph_srcs` array
# declares these two files (it was `fleet_srcs` until #3374 gave the hosted-graph fallback its own
# array — a pair declared in BOTH is copied twice and appears twice in the farm's declared set),
# so any box that has run the farm (or a cell that ran `cell-install.sh`) carries them
# at `$HOME/.pi/agent/scripts/`, with no checkout required.
# The repo-relative form below resolves only where `scripts/` IS A REAL TRACKED TREE. Where `scripts/`
# is the machine-local pointer instead (⛔ a gitignored symlink, never tracked — tortoise#9475), a
# fresh worktree has none until it is materialised there — and that materialiser is a CONSUMER-REPO tool
# (`uv run python tools/link_agent_infra_scripts.py` in tortoise's checkout), not one that exists here.
# Measured 2026-11-03 in a tortoise worktree, which had no `scripts/` at all and returned
# `No such file or directory` for the repo-relative form.
bash ~/.pi/agent/scripts/tortoise-graph.sh health          # is the graph up
bash ~/.pi/agent/scripts/tortoise-graph.sh search 'attestation staleness'
bash ~/.pi/agent/scripts/tortoise-graph.sh get <point-id>
bash ~/.pi/agent/scripts/tortoise-graph.sh evidence 'MEASURED: …' [--to ID] [--pred supports]
bash ~/.pi/agent/scripts/tortoise-graph.sh decision 'DECIDED: …' [--to OPTION_ID]   # --to = the option it CHOSE; a selection CONCLUDES the decision
# SHORTCUT, only where the `scripts/` pointer resolves to the agent-infra scripts tree
# (tortoise ships it; a linked worktree does not until you materialise it):
#   bash scripts/tortoise-graph.sh <same verbs>
```

**Reachability rule.** If the graph cannot be reached, say so out loud — `GRAPH-UNREACHABLE(<cmd + error>)` — and continue the task. **Never silently switch graphs** (a local graph is **not** a substitute: a lane that reads a different graph reaches an answer nobody else can reproduce), and **never silently skip the write** (an unwritten learning is the re-discovery this rule exists to stop). The primitive resolves the key **at call time**, so it works in a long-lived process whose MCP entry pinned an empty bearer; if the key is absent, report it — do not fall back.

---

## ⛔ T3 THREAD CLAIMS — ADOPT WORK IMMEDIATELY (T3CODE_THREAD_ID)

When `T3CODE_THREAD_ID` is set (an interactive/headed T3 Code thread), you are outside Pi's
dispatch path and no background dispatcher will mint a claim for you. As soon as you know the
issue or PR you are working (`issue-<N>` or `pr-<N>`), claim it **before** starting edits:

- call `orchestrator:claim.acquire` with `repo=<your checkout>`, `key=issue-<N>` (or `pr-<N>`),
  `thread_id=<T3CODE_THREAD_ID>` (omitting `thread_id` falls back to the env var);
- if it refuses with `claim-contention`, another live lane owns it — stop and report rather than duplicate;
- renew before the lease expires with `claim.renew` using the latest `commit`; release with
  `claim.release` on completion or abort, using the latest `commit` you hold.

The host-side `tools/fleet/t3_claim_sync.py` publisher also reconciles local T3 threads every tick
and adopts/renews/releases `<host>:t3:<thread_id>` claims from structured metadata
(`pullRequests`/`linkedPullRequest`, branch `fix/<N>*`/`feat/<N>*`/`pr-<N>`, or explicit `#<N>` in the title), but
it runs after a delay — call `claim.acquire` now so there is no unclaimed window. The publisher
adopts a same-owner immediate claim, renews only when the lease nears expiry, and takes over the
generation after its first renewal; from then on settling/archiving the thread is the authoritative
fenced release (a stale agent-held commit will be fence-refused). If the host crashes or goes
offline, the bounded TTL expires and another box may reclaim the key through `claims.sh`.

## Debugging Discipline

When encountering any bug, test failure, or unexpected behavior:

1. **Stop.** Do not attempt to fix it. Do not run commands to "investigate." Invoke the `debug-workflow` skill first — this applies systematic root-cause methodology. Guessing at a fix without structured diagnosis is the #1 source of regressions.

This applies even for "obvious" fixes — the cost of a wrong diagnosis is higher than the cost of verification. Apparent symptoms routinely mislead; the skill enforces the methodology that finds what actually broke.

---

## ⛔ Reading verification state — a rollup is not a result

**A check-run rollup is NOT "is main green".** GitHub keeps every attempt (up to 1,000 per name per check suite, after which older ones are auto-deleted), so one commit can carry dozens of check-runs and the SAME job can hold both `failure` and `success`. **A re-run ADDS a red — it does not clear one** — so the more a flaky check is retried, the redder a green commit looks. Retrying is the correct response to flake and it makes the aggregate worse. (One commit carried dozens of check-runs, one job holding 10 attempts at measurement. Every re-run grows these counts — re-measure before quoting a number, or cite the mechanism and not the integers.)

Read the RUNS, on the EXACT sha, newest attempt per check:

1. `git fetch origin main && git rev-parse origin/main` — a bare `rev-parse` reads the LOCAL remote-tracking ref, only as fresh as the last fetch, and a stale sha yields a false **green** (the inverse error, and the more dangerous one). `git ls-remote origin refs/heads/main` needs no fetch.
2. `gh api "repos/<o>/<r>/commits/<SHA>/check-runs?per_page=100&filter=all" --paginate --jq '.check_runs[]'` — pin `filter=all` (the default is not all: on real commits it returned 26 of 40), and merge every page, because `--paginate` emits one JSON object PER PAGE.
3. **Resolve the workflow before grouping.** A check-run's `name` is the JOB name, not the workflow's, and two workflows can publish the same job name — grouping on the name alone merges them, so the newest of one masks the other (measured: two `packaging-smoke` runs, one `cancelled`, the other `success`). Take the run id from `details_url`, resolve its workflow, and group by **(app.slug, workflow, job name)**, newest attempt per group ordered by **`id`** — `started_at` is nullable (a queued attempt has none) and is a tiebreak only. A check-run with no resolvable Actions workflow groups under its `app.slug` alone; leaving any check-run ungrouped is unsafe, because a check that forms no group can never make the verdict red. Do not group by `check_suite.id`: every re-run gets its own suite, which would shatter one check into one group per attempt.
4. **Decide the verdict by POLARITY, not by vocabulary.** A group whose newest attempt is not `completed` is **in flight** (`queued`, `in_progress`, `waiting`, `requested`, `pending`). Of the completed ones, only `success`, `neutral` and `skipped` are green; `cancelled` and `stale` are non-red. **EVERY OTHER CONCLUSION IS RED — including one GitHub has not documented yet, and a null one.** That allow-list polarity is not invented here: it is the merge rail's, adopted after a real incident in which an unrecognised conclusion was neither red nor pending and a merge went ahead on it — so an unnamed value must never be allowed to fall through a gap.
   Read the surface in this order: **RED if any group is red** — a completed red is final, and nothing in flight can un-fail it; **otherwise NOT YET KNOWN while any group is in flight**; **otherwise GREEN only if the surface is non-empty and every group is non-red.** A missing check is not a green check: if the surface is empty, report that you read nothing there and stop — never extrapolate from absence to green.
5. Never `/commits/<sha>/status` — legacy endpoint: where CI is check-runs it returns `state=pending` with `statuses=0`, which reads as "not green" from a field that was never populated.

**What this rule does NOT decide: mergeability — and step 4's verdict is not a merge gate.** For "may I merge", read the rail, not this rule: `scripts/admin-merge.sh` groups checks by **`(app, name)`** and treats `{success, neutral, skipped, cancelled, stale}` as non-red. Its key merges two workflows that share a job name — the conflation step 3 above separates — and the rail states that as an accepted residual, so it is referenced here, not overridden. **Read the rail to merge; read this rule to know whether the tree is healthy.**

A per-name rollup answers *"has main EVER been red?"* — almost always yes — not *"is main green now?"*. **This false red has already produced a wrong "main is red" conclusion that stalled work on a green main** — the defect is `tortoise#4877`, and the instruction-file divergence it exposed is `agent-infra#1399`.

**⛔ WHEN THE QUEUE — NOT THE CODE — IS THE BLOCKER, REPRODUCE THE LANE AND MERGE ON THAT EVIDENCE.**
Owner ruling, 2026-10-27 (`agent-infra#2936`), first exercised on `tortoise#10184`, whose `docs` lane sat
`queued` behind 98 other runs while the repo held 6 in progress and `ci-queue-health` was *itself* pending.
An indefinite wait for a run the queue has not started is not a gate, it is an outage — so the lane's own
steps are run **locally**, and their output is posted as the evidence the merge rests on.
**OVERRIDES:** the rail's precondition that a merge wait for a run that TESTED the head (`admin-merge.sh`,
*"no run of the lane actually TESTED head"*) — when the queue is the ONLY reason no such run exists, local
reproduction of that lane is the substitute, and the PR states it rather than implying it.
**Name the route, because the rail cannot accept the substitute:** a head with no TESTED run is refused by
the rail unconditionally, so the landing path is the audited `AGENT_ADMIN_MERGE_OVERRIDE=1`, which logs
`admin_merge_override` and *bypasses* the certificate instead of faking one. It must be in the AGENT's
environment before it starts — the gate reads the agent process, not the shell, so exporting it inside a
tool call does nothing. A session that cannot set it, and reaches the raw client instead, **says so in the
PR and does not claim an audit it did not get**. tortoise#10184's first record of its own merge *did* claim
the audited override it never got, so the sentence is written from the failure: a fresh reviewer falsified
it, and the correction is on the PR (comment `6456167700`) — the disclosure is owed *before* someone else
finds it, which is the only version of this rule worth having.
This is bounded hard, and a lane that reads it as a general licence has read it wrong:

- **Review evidence stays mandatory and HEAD-BOUND.** The substitute replaces a *lane*, never the review
  gate: `record-review.sh` at the final head is what makes such a merge legitimate. A push invalidates it,
  so re-record after every fix.
- **Reproduce THAT lane's own steps and post their output.** *"It's docs-only"* is not evidence; the lane's
  own steps are — for tortoise's `docs` job, the conflict-marker check, the generated-artifact `--check`s,
  markdownlint, the link check, **and** the docs-lint baseline that consumes them. That list is tortoise's
  as of this writing, not a spec: read the job in the repo you are in, because `docs` is not the same job
  everywhere (agent-infra runs no docs lane of its own — it ships `docs-ci.yml` to consumers).
  A step that cannot be reproduced on this host is **declared, not skipped** — tortoise's
  `.github/scripts/docs-link-check.sh` pins only the x86_64/aarch64 **Linux** assets, so a macOS `arm64`
  host has no pinned `lychee` (its `DOCS_LINK_CHECK_LYCHEE=<path>` seam is the supported way to supply
  one); where a step stands in, say what was measured instead (no new links added, the one external URL
  resolves, the relative targets exist).
- **A check the change class CAN fail is not droppable.** The ruling names CI-only jobs of the `legal-e2e`
  class as bureaucracy *for a diff they cannot test*; it does not license skipping a check that could catch
  this change.
- **Do not make bypassing a local safety gate a habit.** The ruling names the QUEUE as the blocker; it never
  authorises routing around the `tortoise#1484` script-backdoor guard, and the admin-merge override is a
  **disclosed** exception whose audit record is the whole point — not a quiet way to skip review.

---

- **⛔ TESTS PROVE THE PRODUCT WORKS, AT THE COARSEST SENSIBLE GRAIN — they do not pin the design.**
  Owner ruling (2026-12-03): *"A test that has failed is not necessarily a good test. We don't need
  mega-granular tests because agents can find bugs relatively well. The point is test coverage across
  the functionality, so e.g. 10 overly granular tests are worse than 1 bigger test, as the mega-granular
  tests can have failed but might be testing for a specific design (the code should be the design)
  rather than for an output/functionality."*
  **The code IS the design.** A test asserts an **output or a functionality**; the implementation under it
  is free to change. A test that constrains *how* something is built is not coverage — it is a second,
  worse copy of the design, and it fails whenever the design legitimately improves.
  - **One test per functionality, at the largest sensible grain.** Ten granular tests describing one
    behaviour are worse than one test asserting it: each facet is a design assertion, and any of them can
    red for a reason that is not a defect.
  - **"It caught a bug once" is not evidence to keep it** — the bug may have been the test's own
    assumption about the design. ⛔ Do not use a past failure to justify a test; that reasoning preserves
    exactly the ones that pin shape.
  - **Coverage is counted in behaviours, never in assertions.** Under-covered = a user-visible behaviour
    has no test. Over-covered = the same behaviour has five design-shaped ones.
  - **Keep:** functionality/output coverage; data-loss, security and integrity invariants; customer
    contract surfaces (MCP/SDK calls, the write path, search, onboarding).
  - **Delete or collapse:** shape-pinning (key order, log wording, mock call counts, helper signatures),
    several granular tests for one behaviour (**collapse into one**), tests that exist only to satisfy
    another gate, and fixtures encoding the output of a known defect.
  - ⛔ **Never delete coverage to make CI green** — that is the opposite failure, and it ships bugs.
  - **Measure before deleting.** Report **per-file wall time**, not a test count; a 900 s file and a 0.2 s
    file are both "one file", and an always-loaded file's stale cost figures must be re-measured rather
    than quoted.
  - ⛔ **The treadmill test:** a test whose only job is to verify another test's plumbing (or a guard that
    exists to satisfy a guard) is the bloat this rule names. Fix the seam, or delete the guard — do not
    add a third layer to watch the second.

- **⛔ A MEASUREMENT ARTIFACT IS NOT A STATE — never take a destructive action from a FIRST-MATCH
  reading.** This has now happened **three times on healthy systems**, each caught only because the
  read was re-measured before acting: (1) a compaction **summary** — a cache of a past read, not a
  measurement — nearly got a *healthy* Tortoise graph rebuilt; (2) `pgrep -f '[o]rch-loop\.sh' |
  head -1` produced "**6 controllers for 3 cells**" and nearly got healthy controllers killed (the
  identical bug had **already** been fixed once in `deploy-mac-orchestrator.sh`); (3) the first
  `pgrep` match kept returning a **stale `tmux new-session` client** that lingered ~35 min carrying
  an *old* `MAX_LANES`, making a correctly-configured controller read as misconfigured. In all three
  the datum was real and the **inference** was wrong — which is why the rule is about the read, not
  the number. Before ANY kill / reap / rebuild / prune / reset / relabel: enumerate **every** match
  with its `ppid` **and** `cmdline` (a harness controller is a **3-deep chain** — `tmux client →
  bash -c → orch-loop.sh` — and the DEEPEST process is the controller), prefer the tool's **own
  status verb** over your own count, state **what would be lost if the reading is stale**, and
  re-measure **at the moment of action**. **A failure that repeats inside one short window is the
  signature of an artifact, not a durable state** — and an over-read symptom plus a
  plausible-sounding remedy is exactly how an agent talks a human into a destructive action on a
  healthy system.

- **⛔ A WEDGE VERDICT IS NEVER, BY ITSELF, A REASON TO DISCARD A WORKTREE — read the artifact
  first.** The harness's `Alive state:` / `task_status` report has been measured **false in both
  directions** (#2105, eight cut children across two lanes in one session): it stated
  `dirty=false dirtyPaths=0 headSha=<stale>` on worktrees holding modified files and **seven
  uncommitted commits** — a lane that trusted it would have thrown finished work away — and it read
  four consecutive **not-yet-started** children as `wedged` (alive state: `tickCount=1
  firstTickLagMs=2045960 toolsInFlight=0`), so the work was killed and retried into the same spawn
  latency, 4 and 6 times. `git status --porcelain`, `git log -1` and `git rev-list --count` run in
  the child's OWN worktree are authoritative; a verdict from any instrument is not. The report now
  reads the tree **at report time** and withholds its verdict when the head moved
  (`verdictWithheld=stale-snapshot` / `VERDICT WITHHELD — snapshot is stale`), and a child that has
  never begun a turn reads `not-started`, never `wedged` — **while it is emitting markers**. The
  qualifier is not a loophole: a child emitting nothing at all is the silence class (that is the
  watchdog's own `tier-1 zero-output` parity), so it still reads `wedged` at the silence bound and
  must not be excused as "not started". **The rule survives the fix.**
  "Not started" (nothing was ever in flight) and "stalled" (something was in flight and stopped)
  have **opposite** correct responses — wait or reassign for the first, kill for the second — so
  never treat them as the same event.

## ⛔ Reading lane liveness — an ABSENCE is not a verdict

**A lane can be live and absent from every population the fleet can enumerate.** An orchestrator
lane runs `pi -p --no-session` (`lane.sh` / `fix-one.sh` / `merge-one.sh`), so it writes **no
transcript and no cmux store record**: no session id to enumerate, no JSONL to grow, and no place in
any population built from the cmux hook store or `~/.pi/agent/sessions/`. Measured 2026-10-15: the
scheduled report listed `lanes=22` with the live `fix-<pr>` lane absent, and a controller read
`grep -l <branch> ~/.pi/agent/sessions/*/*.jsonl` returning nothing as CLEAN — over a fixer that was
committing to that branch.

So **grepping the sessions directory for a branch is not a liveness test**, and "the report does not
list it" is not "nobody is on it". For *which lanes exist*, read the durable, holder-authored
**ref-claim registry** — `refs/claims/<pr>-<sha12>`, written by agent-infra's
`scripts/orchestrator-harness/claims.sh` and read by its `tools/fleet/claim_lanes.py`. **Every claim
verdict is an abstention**: `claim-held` asserts a declared **ownership** window, never that a process
is alive, and `claims-unreadable` / `no-claim-visible` / `claim-owner-unparseable` /
`holder-on-foreign-box` / `claim-holder-unverifiable` are **not** freedom — an absent key is a
HEAD-scoped, transient fact (refs are deleted on release and pruned on expiry, and a live lane has a
*designed* no-claim window between `fix-one.sh`'s release and `merge-one.sh`'s re-claim).

**One verdict function** (agent-infra's `tools/fleet/liveness.py`), never a second: a reader acquires
evidence, it does not decide a state. The five states, the ordering, the abstention doctrine, and the
four inputs: agent-infra's `docs/ops/fleet-liveness.md`.

The paths above are **agent-infra's**; a consumer repo that has not materialized that tree still owes
the RULE — an absence is not a verdict, and a lane's absence from a population is not evidence about
the lane.

## Sub-agent Dispatch

Use Pi's `task` tool for all sub-agent work. Sub-agents have isolated context → construct their prompts with exactly what they need.

**⛔ Model override prohibition:** Do NOT pass `model: "claude-sonnet"` or any non-DeepSeek model to the `task` tool. Only DeepSeek is configured for general use. Overriding will cause the sub-agent to fail with "No API key found for anthropic."

<!-- REPO-SPECIFIC: Add tool-specific exceptions here (e.g., design_reviewer for Claude Opus) -->

<!-- REPO-SPECIFIC (agent-infra): builtin task-dispatch ledger + task-session retention (#783) -->
## Durable Dispatch Record & Task-Session Retention (#783)

**Every builtin `task` dispatch that settles abnormally writes one immutable outcome row**
— one row per spawn *attempt*, not per dispatch. The row identity is
**`dispatchId` + `childSessionId` + `attempt`** — never `dispatchId` + `attempt`, because
`attempt` is a **per-leg** ordinal: `retry()` restarts it at 1 on every leg (primary, each
failover hop, and the provider-fallback leg), so a multi-leg walk writes several `attempt=1`
rows under one `dispatchId`. (On the `--no-session` degrade, `childSessionId` is null for
every attempt, so the identity degrades to `dispatchId` + `attempt`.) Dispatches that settle
successfully write no row — **except the success-but-silent settle** (exit 0, empty stdout,
no `sessionEnded`), which is recorded as `reason: "clean-empty"` because it is
indistinguishable from a silent loss to a ledger reader. The row lands in the
**existing** dispatch ledger, `~/.pi/agent/audit/provider-failover.jsonl` (JSONL,
`event: "dispatch-outcome"`; gate `DISPATCH_LEDGER`, default ON) — never a new file. Its
`dispatchId` is the dispatch's `TASK_HEARTBEAT_NONCE`, so it joins the #512 usage and #476
failover rows on one key in one file (#796 consumes it). The ledger is **append-only**: a written
row can never be edited, so a reader that needs to **amend** an outcome must append a
**follow-up row keyed by `dispatchId` + `childSessionId` + `attempt`** — never rewrite history.

**Each dispatch also keeps its child's transcript** under `$TASK_SESSION_ROOT` (default
`~/.pi/agent/task-sessions/`), a **mode 0700** root with one `<uuid>/` directory per spawn
attempt.

**Retention is owned, bounded, and dry-run by default.** Owner: **the organisation-design-team
operator on call for agent-infra**. Bounds: `TASK_SESSION_MAX_AGE_DAYS` (7) **or**
`TASK_SESSION_MAX_BYTES` (2 GiB), whichever binds first, evicting oldest-non-live first. The
shipped job (`com.eldato.pi-task-session-prune`) is **DRY-RUN**;
**arming it is a separate manual step owned by that operator** (with a dated trigger). Until it is
armed the bounds do not bind — a known, accepted state, not a silent one.

**Tolerance rule:** rows written by other framework versions may **lack identity fields**
(`dispatchId`, `childSessionId`, `attempt`, `dispatchClass`). Readers must **tolerate absent
fields** and must not throw on a missing one.

## Batch Implementation & Parallel Dispatch

**Never ask "sequential or parallel?" — always plan the optimal parallelization yourself.** The default is maximum parallelism. The user started the session to get work done, not to manage a task queue.

### Decomposition maps parallelism

When decomposing work (epic or multi-issue batch), explicitly map what can run in parallel:
- Scope/plan multiple independent issues simultaneously via sub-agents
- Run one issue end-to-end while scoping others in parallel
- Launch an issue as soon as its blocker is done — don't wait for the full batch

### Maximize sub-agent utilization

- While waiting for a human gate (UX approval, design review) → dispatch sub-agents for other independent work
- Non-blocking research, scoping, or implementation on unrelated issues runs in background
- The controller (you) handles human interaction; sub-agents handle everything else

### Dependency-aware launch

The `**Depends on:**` field in any child issue body (or the `Depends on` column in `epic-decompose` output) is the parallelism map — if no dependency is listed, the issue is safe for parallel dispatch.
When issue B depends on issue A's scoping/plan but not its implementation:
1. Launch issue A's scoping + issues C, D, E scoping in parallel
2. As soon as issue A's scoping returns → immediately launch issue B
3. Don't wait for C/D/E to finish — B's blocker is gone, B starts now

Implement issues directly inline where practical. Group related micro-issues into a single batch PR. For cross-session epic batches, use `epic-executor/SKILL.md`.

---

## Data Access Transparency

Announce with a brief FYI **before** accessing:

1. **External services** — MCP servers, web searches, API calls
2. **Files outside the project directory** — anything not under the current repo
3. **Sensitive files** — `.env`, credentials, keys, tokens, secrets

Format: `📡 [source] — [what] — [why]`

Does **not** apply to: routine project file reads, git operations, local shell commands, context7 doc lookups.

---

## File Pre-Existing Bugs

When you encounter a **pre-existing bug** (not introduced by your current work), **file a GitHub issue for it.** Do not treat "out of scope" as a reason to skip. Known bugs carried silently forward accumulate into build rot. **Unless the symptom check above shows it is a symptom of an existing issue** — then add your evidence as a comment on that issue instead; filing is the duty only when no root already exists.

**Admission control applies to machinery findings — see Product Over Process.** Classify the *machinery* finding A or B *before* filing. **A** — file it, always (unless the symptom check above shows it is a symptom of an existing root). **B** — file it only with a stated consequence; if the honest answer is "nothing but time", do not file it. A pre-existing **product** bug is filed as before — **unless the symptom check above shows it is a symptom of an existing issue** — the A/B test governs machinery, not the product.

---

## Editing Rules

- **Never use sed for multi-line code changes.**
- **Never use `git add -A`** — always stage specific files.
- **Prefer the `edit` tool over `write`** for targeted changes to existing files.
- **Commit messages: always `git commit -F <file>` — never `-m`, never a heredoc.** The message
  message file goes in a **repo- and worktree-unique temp directory**, never a shared
  `/tmp/commit-msg-<branch>.md` — a branch name is unique per repo, not globally, so concurrent
  sessions in different repos silently overwrite each other's message (#729). The path is
  `${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md` —
  `write` the message there (the write tool creates the directory), then commit with `-F`.
  `--absolute-git-dir` is per-repo AND worktree-aware — a linked worktree gets *its own* gitdir —
  and its `cksum` names the directory, so cross-repo and cross-worktree collisions cannot happen
  in practice — a 32-bit digest makes a clash a ~1-in-4-billion coincidence rather than the
  *guaranteed* clash the old fixed path produced.
  ⛔ **Never put it under `.git/`.** That was the first attempt and it is refused: the
  `main-worktree-guard` extension freezes any `.git/…` write as *hub git-metadata* for every
  unhatched session — the fleet default for `task` children — so the mandated `write` would be
  blocked and the agent left to improvise. `$TMPDIR` keyed by the git-dir checksum gives the same
  uniqueness, entirely outside every checkout. (Two sessions in the *same* worktree on the *same*
  branch still share the file; that case was always racy at the index level anyway.)
  ⛔ **Every bash tool call is a FRESH SHELL, and one call must not both assign and commit.** A
  `MSG=…` set in one call is **unset** in the next, so a later `git commit -F "$MSG"` commits from
  an **empty path** and `rm -f "$MSG"` silently removes nothing (both verified). Assigning `MSG`
  in the same call as the commit is *also* refused by the verification gate ("in-batch mutation
  chain"). So put the substitution **inline in the commit command** — no variable:
  `git commit -F "${TMPDIR:-/tmp}/pi-commit-msg-$(git rev-parse --absolute-git-dir | cksum | cut -d' ' -f1)/$(git rev-parse --abbrev-ref HEAD | tr '/' '-').md"`,
  then delete the message file in a **separate** call, re-deriving the path the same way.
  Both `-m "…"` and heredocs pass the message
  through the shell first — backticked spans run as command substitution, `$VAR`/`$(…)` expand,
  `${…}`/`{{ }}` break — and the failure is **silent**: the substitution yields an empty string,
  git accepts the mangled result, and only a human reading the log sees the hole. The
  `commit-msg` hook warns on the signature (unbalanced backticks, or a doubled space where inline
  code should be) when husky hooks are installed — do not rely on it running (#672). On a hit:
  amend **before** pushing; if it is already pushed, post a correction note instead of silently
  force-pushing. Worked example: `skills/commit-workflow/workflow/02-commit-pr.md`.

#### Code Comments and Annotations

**A code comment explains WHY, and that is all it is for.** 1–3 lines stating an invariant, a
non-obvious trap, or a decision reference (`#N`) — never a review-cycle diary (`round 5`, `P3`), a
restated count, a line-number citation, or a multi-paragraph proof of the mechanism. Long
"what-it-does" commentary is *more* dangerous once stale than a short "why" line: it reads as
authority while describing code that has since moved (measured: `scripts/record-review.sh` was
63.5% comment lines, much of it review history, and `#4363` spent 12 of 21 commits rewriting it).

- **Delete over patch.** When a review flags an inaccurate internal comment, docstring or stale
  annotation, **delete** the wrong sentence or block. Appending a correction essay manufactures
  the next round's surface.
- **Never push a commit solely for a `P3` annotation nit** once the executable code is clean.
  Internal code and test comments, non-contract docstrings, inline review-cycle provenance,
  restated counts, commit-message wording and PR-body phrasing are **non-blocking**: report them
  and move on.
- **The boundary is executability.** Anything a machine or an operator *follows* — `AGENTS.md`,
  `templates/**`, `skills/**`, `.github/**`, `.husky/**`, `enforcement/**`, `docs/ops/**`,
  `MEMORY.md`, `VENDOR.md`, `config/surface-manifest.yml`, `config/ci-surfaces.yml` — plus any
  public API/CLI contract or runbook command **still blocks when it is wrong**. A comment about
  code is prose; an instruction that runs or is followed is a contract.
- **A reviewer grades prose as `[P3]`, never as `[P2]` to signal thoroughness.** Zero `P0`–`P2`
  findings is a **CLEAN** verdict with non-blocking notes, not an `ISSUES` verdict.

> **OVERRIDES:** `#1537`'s rule that an inaccurate code comment can block once it names a wrong
> outcome — narrowed by the 2026-12-09 owner ruling (*"after two cycles of review, the code itself
> was good, and then it ended up doing six more cycles reviewing the annotations about the
> code"*): internal annotation precision is `P3` by default, while executable/protocol docs and
> public contracts keep full blocking force. Reopening this needs evidence on `#4384`, not one more
> review round.

## ⛔ HARD RULE: Durable Paths — never park work under `/tmp`

**`/tmp` is swept, and the sweep is silent.** macOS periodically clears `/tmp`/`/private/tmp`. On a
**Linux cell** the mechanism is *not* a reboot: `/tmp` is not its own mount there, so
`systemd-tmpfiles --clean` removes an entry once it ages out of the box's `tmpfiles.d` window (`D /tmp …
30d` on this fleet's Ubuntu/systemd-255 image, `10d` on some others) and the reapers walk it too — the
box looks healthy for a while and then goes silently dead (`docs/ops/controller-service.md:72-74`;
`docs/ops/disk-consumers.md:259`). "Cleared on reboot" would read as *safe until the next reboot*, which
is the unsafe direction. The rule is therefore **durable vs volatile**, not one literal path: `$TMPDIR`
is a *different* directory (`/var/folders/…` on macOS) with its own cleanup policy (idle-based, days) —
fine for a message file that lives seconds, **not** durable for a worktree or a plan.

- **⛔ On a CELL, "under `/tmp`" is not the test — the durable ROOT is.** The cells keep their home under
`/tmp` (`HOME=/tmp/cell-home`, with the checkouts also there — `/tmp/cell-t3` is the tortoise tree and
`/tmp/cell-ai` the agent-infra one — `docs/ops/disk-consumers.md:31-33,42,46`), so both roots prescribed
below are *themselves* under `/tmp` there and a bare "never under `/tmp`" is unsatisfiable. The durable
roots on a cell are `CELL_HOME`, the cell's own repo checkout, and `$AGENT_INFRA_PATH` — the same set
`docs/ops/controller-service.md:78-82` accepts, having recorded that "under `/tmp`" "alone cannot be the
rule without blocking every cell bring-up". So never `/tmp/wt-*` on a cell either, but
`<cell-repo>/.worktrees/<type>/<name>` is durable **because it is the cell's working filesystem**, not
because it escapes `/tmp`.

- **Worktrees go inside the repo**: `<repo>/.worktrees/<type>/<name>` — on a cell, durable **because the
repo IS the cell's working filesystem** (see the carve-out above; the repo is itself under `/tmp` there,
so this bullet does not claim it escapes the sweep), and elsewhere because it is outside `$TMPDIR`. Never
`/tmp/wt-*`, `/private/tmp/wt-*` or `$TMPDIR/wt-*`. Measured twice in one session (2026-10-12→13):
`/tmp/wt-agent-infra` and `/tmp/wt-7860` vanished under live lanes, and the dispatch then failed `ENOENT
(spawn cwd: …)` — a lost *directory* reported as a spawn bug (#1698).
- **Durable artifacts** — the plan, the problem statement, review findings, a note you will still need —
belong in `~/.pi/agent/state/`, the repo, or **the issue itself**. A `/tmp/*.md` is not recoverable from
git because it was never committed; that is the same reasoning the commit-message rule above already
applies to its own temp file.
- **Ephemeral scratch is fine, and only that.** A self-removing scratch checkout (agent-infra:
`scripts/scratch-worktree.sh run`, root `$SCRATCH_WORKTREE_ROOT`, **default `/tmp`**) is for a throwaway
command — never the home of work you would have to recover.
- **A `cwd` in a spawn failure is about the DIRECTORY, not the install.** `task()` names it (#1698):
`⛔ THE SPAWN CWD DOES NOT EXIST … this is NOT a missing pi install`. Check the directory first.

### A dead worktree record: `prune` handles it — unless the record is LOCKED

Measured (git 2.43.0, 2026-11-08, one throwaway repo / three records): after `rm -rf` of a worktree
directory, `git worktree list` marks an **UNLOCKED** record `prunable` — a LOCKED one still reads `locked`
and is never marked, which is why it is easy to miss — and a plain `git worktree prune` **removes the
unlocked one immediately** (`-v`: `gitdir file points to non-existent location`; plain prune expires *now*,
not in three months). Two documented ways it then survives:

| why it survived | measurement |
|---|---|
| **`git worktree lock`** | prune skips it **silently** — rc 0, no warning — and `git worktree remove --force` refuses (`cannot remove a locked working tree`). This is the one silent skip. |
| `git gc` instead of prune | a freshly-dead record is **still listed** after `git gc` — it honours `gc.worktreePruneExpire`, default **3 months** |

Remedy, scoped to **your own** record: `git worktree remove <path>` — it removes a record whose directory is
gone (measured rc 0) and REFUSES on a tree with uncommitted **tracked or untracked** changes (`contains
modified or untracked files`). That guard does **not** cover **ignored** files: a `.env` or a `node_modules/`
leaves `git status` clean, so `remove` succeeds and deletes them (measured rc 0). Check first with
`git -C <path> status --porcelain --ignored`, which is what `scripts/stale-worktrees.sh` does before its own
removals. On a LOCKED record `remove` refuses (`cannot remove a locked working tree`), so run
`git worktree unlock <path>` first — but do **not** chain the two with `&&`: `unlock` on an UNLOCKED record
is itself `fatal: '<path>' is not locked`, which would skip the removal. `remove -f -f` overrides both the
lock and the dirty guard, so it discards uncommitted work — use it only when you mean to.
⛔ **Never run a bare `git worktree prune` as housekeeping.** It takes **no path argument**
(`git worktree prune [-n] [-v] [--expire <expire>]`) — **no path filter**, so within the repo it runs in it
deregisters EVERY record whose directory is momentarily unstat-able (an unmounted volume, a permission blip),
destroying an unrelated checkout whose files are still on disk. `-C <repo>` scopes it to one *repo*, which is
how the gate-guarded `scripts/pi-reap-worktrees.sh` uses it; the measurement behind the ban is recorded at
`scripts/stale-worktrees.sh:145-150`, and `#1141`'s tracker entry does not carry it.

## ⛔ Private Strategy, Competitor & GTM Outputs — Route to `premise-labs`

`competitor-research`, the strategy authoring skills (`define-product-strategy`, `define-strategy`,
`define-team-strategy`, `strategy-builder`) and `code-review`'s Reviewer B all test repo visibility
first: `gh repo view --json isPrivate --jq .isPrivate` → `false` is public, and a visibility that
cannot be established is treated as **PUBLIC**. In a public repo those artifacts go to the private
company repo, resolved once as `${PREMISE_LABS_PATH:-../premise-labs}` — **export
`PREMISE_LABS_PATH` to the absolute path of the `premise-labs` clone**, because the relative default
only resolves from a repo root, not from a `.worktrees/<type>/<name>` lane. The override for a document
that is genuinely public is `audience: public` in YAML frontmatter (or an inline
`# public-repo-ok: <reason>`); a document also marked `audience: private` or `confidential: true` is
never overridden the other way.

## Search

A recursive search is the fleet's most expensive habit. An ignore-blind walk started at a repo root
descends into `.worktrees/*/node_modules` — 169 GB in one checkout — and the #1069 live evidence shows
three concurrent sessions holding load ~18 on 10 CPUs for 80 minutes. See `docs/ops/load-policy.md`.

**Rule: never start a recursive search at a root you have not bounded.** Prefer an index-bounded
primitive; if you must walk, bound the walk explicitly.

### Use

Every command here is bounded — by the index, by an explicit non-root start point, or by an explicit
exclusion.

```bash
rg -n 'pattern' -g '*.py'                 # honours .gitignore; .worktrees/ is skipped as a hidden path
git grep -n -e 'pattern' -- '*.py'        # reads the repo index; the fallback when `rg` is absent
git ls-files --others --exclude-standard  # the untracked files `git grep` cannot see
rg --files -g '*.ts'                      # enumerate files instead of searching them

# Explicitly bounded walking, for the questions the primitives above cannot answer
grep -rn 'pattern' --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=.worktrees
find src/ -name '*.ts'                    # an explicit, non-root start point
find . -maxdepth 3 -name '*.ts'           # a depth bound
find . \( -name node_modules -o -name .worktrees \) -prune -o -name '*.ts' -print
```

`git grep` and `git ls-files` see **tracked** files only — pair them with
`git ls-files --others --exclude-standard` when untracked files matter, and note that `git grep`
requires a git work tree. `rg`'s dialect is Rust, not BRE: alternation is `|`, not `\|`, and
`--include` is spelled `-g`. Re-check a translated pattern against that switch.

### Avoid

These shapes walk the whole tree. A runtime guard (`extensions/search-guard`) refuses them and names a
replacement.

```bash
grep -r 'pattern'
grep -rn 'pattern' .
find . -name '*.ts'
find / -name '*.ts'
```

If the guard blocks a search you believe was legitimate, the block reason names the bounded form to use
instead. `SEARCH_GUARD_DISABLED=1` is the documented escape hatch and should stay rare.

## Tool Quality & Retirement

- **Two-strikes rule:** If any pipeline tool or script requires >1 manual-fix cycle per use, file a retirement issue. Don't accumulate patches.

---

## Documentation Filing Protocol

Before recording any information, find the correct home first:

1. **Behavioral rule for agents?** → in this file (`AGENTS.md`)
2. **Does a `docs/` file already cover this topic?** → Check your docs index and update that file
3. **New concept with no existing doc?** → Prefer extending an existing `docs/` file over creating a new one. If a new file is genuinely needed, register it in your docs index
4. **Raw coding gotcha** (trips you up mid-code, no natural docs home)? → One concise line in `MEMORY.md`

<!-- REPO-SPECIFIC: Add your doc routing rules (e.g., "For topic-to-file routing, see docs/00_index.md") -->
<!-- REPO-SPECIFIC (agent-infra): doc routing — this repo has no docs index. -->
**Fleet session liveness** (the five states, the identity ordering, the abstention doctrine): see `docs/ops/fleet-liveness.md`.

### Entity Annotation

When writing or updating any doc in `docs/`, auto-populate entity metadata from session context:

- `aboutSubjects` — from session team context, `ownedBy` in frontmatter, team detected from file path
- `aboutObjects` — from governing agreement, parent epic reference, repo name
- If ambiguous, ask: "This doc references entity X — is that correct?"
- Never leave entity fields empty when context is available

<!-- REPO-SPECIFIC: Reference your ontology doc for entity types and predicates. Canonical ontology: tortoise repo `docs/ONTOLOGY.md` (v3.1) — fetch: `gh api repos/daniel-ospina/tortoise/contents/docs/ONTOLOGY.md --jq .content | base64 -d` (§1.1 types, §2.2 predicates). In repos that keep a docs/teams tree (eldato layout), reference `docs/teams/<team>/domains (S1)/<domain>/ONTOLOGY.md` if present. -->


## Memory Hygiene

- `MEMORY.md` must stay under 150 lines.
- `MEMORY.md` = raw coding gotchas only (things that bite mid-code). Not an implementation log, not a docs index.
- Format: `[category]: [what broke] → [root cause] → [the fix]`

## Memory Contracts

After key triggers, write back to the correct target. **Verifier-triggered, not agent-triggered.** Append, never rewrite. Contradictions escalate via `⚠️ CONTRADICTION:` prefix. Cross-domain: explicit only.

Format: `[category]: [what broke] → [root cause] → [the fix]`

<!-- REPO-SPECIFIC: Add your repo's triggers/targets here.
| Trigger | Target |
|---------|--------|
| Task complete (code gotcha) | `MEMORY.md` (cap 150 lines) |
| Task complete (no gotcha) | Plan doc `## Learnings` |
| Bug fixed | `docs/teams/<team>/domains (S1)/<domain>/gotchas.md` (eldato layout) + `MEMORY.md` |
| Session complete | Your session postmortem + `MEMORY.md` for friction patterns |
-->

<!-- REPO-SPECIFIC: Add human-gated vs agent-autonomous filing rules here -->

## Key Differences from Claude Code

| Claude Code | Pi |
|---|---|
| Agent tool / Skill tool | `task` tool for sub-agents, skills loaded from files |
| `model: sonnet/opus` frontmatter | Ignored — Pi uses its own model selection |
| `allowed-tools` with granular Bash | Use Pi's tool names: `read write edit bash grep find web_search web_fetch todo_write task` |
| MCP servers via `.mcp.json` | MCP tools available via mcp-client extension |
| `superpowers:skill-name` references | Use skill name directly (e.g., `commit-workflow`) |

---

<!-- 
REPO-SPECIFIC — Add below this line:
- Skill compliance table (trigger | skill | consequence)
- Repo-specific gates (Tortoise, DB migrations, deploys, worktrees)
- Component catalog references
- UX design gate
- Migration conventions
- CI pipeline references
- Tool-specific exceptions (design_reviewer, etc.)
- Memory contracts and filing targets
- Ponytail mode / session hooks
-->
