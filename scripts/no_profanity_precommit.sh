#!/bin/bash
# no_profanity_precommit.sh — refuse a commit whose staged text adds swearing.
# The repository, .ccmemory/ included, is published on GitHub; sessions have
# copied the owner's words verbatim into memory and every release push carried
# them out.  This checks what a commit ADDS (staged text files only, binaries
# skipped) and names each offending file and line.  The one file left out is
# this script, whose pattern is the list of words it looks for.
#
# Install: ln -sf ../../scripts/no_profanity_precommit.sh .git/hooks/pre-commit
# Exit 0 clean, 1 refused.
set -u
P='\b(fuck[a-z]*|shit|shits|shitty|goddamn[a-z]*|god damn|damn|damned|damnit|jesus|bullshit|wtf|crap|crappy)\b'
hits=$(git diff --cached --no-color -U0 --diff-filter=ACMR -- . ':(exclude)scripts/no_profanity_precommit.sh' \
    | awk '/^\+\+\+ b\// {f = substr($0, 7)} /^\+[^+]/ {print f ": " substr($0, 2)}' \
    | grep -i -P "$P")
[ -z "$hits" ] && exit 0
echo "pre-commit: refused -- staged text contains swearing (published on GitHub):" >&2
echo "$hits" | cut -c1-160 | sed 's/^/  /' >&2
exit 1
