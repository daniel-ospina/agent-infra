---
name: optimization-loop
description: Guides iterative improvement of products, processes and systems. Useful for framing problems, comparing alternatives and learning across experiments.
subjects.team: organisation-design-team
---
> ⛔ **This skill MUST be read in full.** Choose the suggestions that fit the task in any order.

# Optimization loops

- **Start from a consequence.** Whose decision or action should improve? Observe what happens today, end to end.
- **Consider the Double Diamond.** Explore different explanations before settling on the problem. Explore different solutions before choosing one to test.
- **Zoom in and out.** Ask why the problem matters and how it arises. Look for the level where a change would have the most leverage.
- **Research and brainstorm.** Use `research` to compare internal evidence, prior decisions and current external best practices. Look for new ways to frame the problem and generate your own alternatives.
- **Find the boundary.** Try adjacent cases. Change one fact that should flip the result, then one detail that should leave it unchanged. Where does the failure stop?
- **Challenge the diagnosis.** What evidence would disprove it? Check what information was available where the failure occurred.
- **Compare lean designs.** Try removing steps. Favor general solutions over special cases, brittle rules or longer prompts.
- **Predict and reflect.** Which cases should improve, and why? Use surprises to revise your explanation or change direction.
- **Challenge the metric.** How could the score improve while the outcome gets worse? Test whether the evaluation catches that case.
- **Run controlled comparisons.** Choose a baseline, success measures, budget and stopping point. Pair variants on the same cases. Try interacting changes separately and together. Repeat noisy trials.
- **Account for maturity asymmetry and refinement headroom.** Could a rough first version beat a mature incumbent in 1–3 passes? Trace failures to separate prompt, schema, parsing and edge-case fixes from structural limits. Give promising challengers those passes. Compare against the baseline and, where relevant, an equally refined incumbent.
- **Inspect model × process interactions across scenarios.** Which failures do pass rates hide? Compare failure patterns by scenario family for each promising model and process pair. A smaller model may excel at choosing among fixed options yet fail when one prompt handles the whole task.
- **Try to break the winner.** Iterate on a small, varied sample. Confirm gains on the broader battery and unfamiliar case families. Replace holdouts used for tuning. Check for regressions, uncertainty and cost.
- **Build on previous learning.** Use `tortoise-decide` for decisions and `how-to-use-tortoise` to connect goals, subjects, objects, work, hypotheses, experiments, findings and sources. Record variables, controls and failed approaches so other agents can build on them.

---
> Continue following the workflow for the task at hand. These guidelines are optional.
