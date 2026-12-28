# Named workers

This kit installs six worker agents, each with its model, effort and tools pinned in its frontmatter.

- When you hand work to a subagent, spawn one of them by name. Do not use the general-purpose agent: the Agent call
  has no effort parameter, so only a named worker runs at a known effort.
- Pick the tier by the work:
  - `worker-haiku`: locating and reading only (find a file, read a log, quote a line); it never edits.
  - `worker-sonnet-low` / `worker-sonnet-medium`: fully specified work that a test, build or script checks.
  - `worker-opus-medium`: the default for everything harder (multi-file changes, debugging with an unknown cause).
  - `worker-opus-low`: single-file, fully specified work that is too hard for Sonnet.
  - `worker-opus-high`: the redo after a `medium` worker's review failed, or a review handed over (the kit's review
    gate says when); never a first pick.
- The worker does not see this conversation: give it everything in the prompt, and name the kit's bin folder as
  `KIT_BIN={{kit_bin}}` (its agent file calls the kit's tools through `$KIT_BIN`).
- When your session's memory is a composed folder (`~/.claude/memory-sessions/<name>/`), name it as
  `MEMORY_DIR=<path>`: the worker reads that index instead of the project's.
- Its `description` leads with its tier in brackets, then the ledger project and id — `[opus/high] <project> #<id> Extract the billing module` — so the panel shows the tier and spend-report ties the worker's tokens to the entry.
- It reports briefly and writes the full result to a file: check that file before you rely on it.
