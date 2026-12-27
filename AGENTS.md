# Documenting Non-Obvious Knowledge

Record durable, hard-to-discover facts as comments directly in the most relevant file—on the specific line or block when applicable, or at the top of the file when broader. Keeping context co-located with the code ensures future agents and humans see it when working in that area without loading unrelated facts into every session.

## What to Comment

Default to **not** adding comments when code is self-explanatory. Leave a comment only for durable facts that cannot be deduced from the repository alone:

- **External & environment constraints**: contracts with encrypted `secrets/*.age` files, out-of-band manual setup, host/hardware limits, or third-party service quirks not visible in the repo.
- **Dead ends & workarounds**: approaches, tools, or configs that were tried and discarded, and *why*—so nobody re-introduces them.
- **Non-obvious intent**: deliberate tradeoffs, ordering requirements, or user preferences where the "obvious" refactor would break an unstated requirement.

Do **not** comment:

- Anything deducible from the code, config options, or `git log` (what a block does, module summaries, standard behavior).
- In-progress task state, TODOs, or chronological notes.

## How to Maintain Comments

- **Place as tightly as possible**: attach the comment to the exact option, line, or block it governs; use a file-level comment only when the fact applies to the file as a whole.
- **Keep comments terse**: write 1–3 lines stating the concrete fact and *why* (plus a removal condition if temporary, e.g., an upstream bug).
- **Keep them current**: update existing comments in place when behavior changes, and delete comments invalidated by your changes.
- **Edit alongside your changes**: add, update, or remove these comments directly as part of your work—no need to ask first.
