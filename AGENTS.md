# Persistent Memory

This repository keeps persistent agent memory in `MEMORY.md` (checked into git).

## Reading

Read `MEMORY.md` at the start of non-trivial tasks, especially before proposing architectural changes, refactors, or debugging strategies.

## What to Record

Default to **not** writing. Only record durable facts that are impossible or hard to deduce from the code itself:

- **Dead ends**: approaches, tools, or configs that were tried and discarded, and *why*.
- **External & environment constraints**: host/hardware limits, out-of-band manual setup, or third-party service quirks not visible in the repo.
- **Non-obvious intent**: deliberate tradeoffs or user preferences where the "obvious" change would break an unstated requirement.

Do **not** record:

- Anything deducible from code, config files, or `git log` (repo layout, module summaries, port lists, standard commands).
- In-progress task state, TODOs, or chronological session logs.
- Rationale tied to a single code block — put a short comment directly in that file instead.

## How to Maintain `MEMORY.md`

- **Edit or delete over append**: treat `MEMORY.md` as a current-state snapshot, not a log. Update existing entries in place when understanding evolves; delete entries invalidated by your changes or no longer relevant.
- **Keep entries terse**: group under short topic headings; write 1–3 lines per bullet stating the concrete fact and the reason (plus a removal condition if temporary).
- **Stay small**: keep `MEMORY.md` under ~120 lines. Consolidate or prune before adding.
- **Keep diffs easy to review**: edit `MEMORY.md` directly alongside your changes when warranted—no need to ask first—and briefly note any memory additions, edits, or deletions in your final response.
