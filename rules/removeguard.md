# Recursive deletes

- A recursive delete names its target by a literal path, or by `${VAR:?}` so an empty value stops it; never by a bare
  `$VAR`, an inherited variable (`$TMPDIR`, `$HOME`, `$PWD`) or a command substitution. A hook denies those shapes.
- Prefer `{{kit_bin}}/saferm [-n] <path>` (`-n` shows what it would remove).
- Remove a git worktree with `git worktree remove <path>`, never with `rm`.
- Never hide a delete in a script file, `eval` or `bash -c "$x"` to get past the hook.
