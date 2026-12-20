# Killing processes

- Never run `pkill` or `killall` (a hook denies both): a pattern kill reaches every matching process, other Claude Code
  sessions included.
- Kill a process you started by the pid you recorded when you started it (`$!`): `kill <pid>`.
- To kill by pattern, list with `{{kit_bin}}/safekill -n '<pattern>'`, then run `{{kit_bin}}/safekill '<pattern>'`.
  When it refuses, narrow the pattern or kill the listed non-session pid by hand; never work around it.
