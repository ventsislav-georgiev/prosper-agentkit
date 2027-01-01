#!/bin/sh
# SessionStart hook: part 2 of the standing rules. Claude Code caps each hook's output, and a hook piece cannot pass
# arguments, so the second part needs a script of its own. compactguard.py does the work.
exec "${0%"${0##*/}"}compactguard.py" --part2
