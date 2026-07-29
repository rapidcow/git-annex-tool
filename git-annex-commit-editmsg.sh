#!/usr/bin/env bash

echo >&2
echo "****** enter git-annex-commit-editmsg ******" >&2

if [[ -n "$GNUDATE" ]]; then
    echo "using provided GNU date $GNUDATE" >&2
elif command -v gdate > /dev/null; then
    echo "you have gdate. i'll pretend that's GNUDATE." >&2
    GNUDATE=gdate
else
    echo "guessing that GNUDATE is date on your platform." >&2
    GNUDATE=date
fi

message="$(git config annex.commitmessage)"
if [ -z "$message" ]; then
    message="update"
fi

GITDIR="$(git rev-parse --git-dir)" || exit $?
if ! [ -d "$GITDIR/annex" ]; then
    echo "error: $GITDIR missing the /annex directory" >&2
    exit 1
fi

printf %s "$message" > "$GITDIR"/annex/COMMIT_EDITMSG
echo >> "$GITDIR"/annex/COMMIT_EDITMSG

authordate="$($GNUDATE +'%s %z')"
echo "author date: $authordate" >&2
mode="$1"
shift
if [ "x$mode" != "xnoedit" ]; then
    touch "$GITDIR"/annex/COMMIT_EDITMSG.lck
    echo "note: edit mode on: please open $(realpath "$GITDIR")/annex/COMMIT_EDITMSG in" >&2
    echo "note: your editor and review if everything looks alright!" >&2
    echo "note: when you are done, remove the lock file right next to the" >&2
    echo "note: same file, except with an .lck suffix. I will wait..." >&2
    echo "note: for your convenience, here is a command you can use:" >&2
    echo "note:    cd '$(realpath "$GITDIR" | sed "s/'/'\"'\"'/g")'; \$EDITOR annex/COMMIT_EDITMSG && rm annex/COMMIT_EDITMSG.lck; cd -" >&2
    echo "note: If you are unsatisfied with the edit, exit with a >0 status," >&2
    echo "note: and the lock file won't be removed." >&2
    echo "note: (for example, in Vim, quit with :cq rather than the regular :q.)" >&2
    echo "note: I will be watching the lock file..." >&2
    while [[ -f "$GITDIR/annex/COMMIT_EDITMSG.lck" ]]; do sleep 1; done
    echo "note: lock file disappeared. hopefully that was you :)" >&2
    if ! [[ -f "$GITDIR/annex/COMMIT_EDITMSG" ]]; then
        echo "WARNING: you deleted COMMIT_EDITMSG. i'll continue to" >&2
        echo "WARNING: commit because otherwise git-annex would anyways." >&2
        echo "WARNING: it's okay though; you can probably edit the" >&2
        echo "WARNING: commit yourself afterwards..." >&2
    fi
fi
commitdate="$($GNUDATE +'%s %z')"
echo "commit date: $commitdate" >&2

# deleting trailing/leading lines? https://stackoverflow.com/a/57813295/19411800
# the flags are important, btw: https://superuser.com/a/887582
printf '$ cat %s/annex/COMMIT_EDITMSG\n' "$GITDIR" >&2
grep -v ^# "$GITDIR"/annex/COMMIT_EDITMSG | perl -p -e 's/^(\\*)\\#/$1#/' |
    perl -0pe 's/^\n+|\n+(\n)$/\1/gs' | sed 's/^/> /' >&2
grep -v ^# "$GITDIR"/annex/COMMIT_EDITMSG | perl -p -e 's/^(\\*)\\#/$1#/' |
    perl -0pe 's/^\n+|\n+(\n)$/\1/gs'

rm "$GITDIR"/annex/COMMIT_EDITMSG

echo "note: once git annex commits your message, update the times" >&2
echo "note: in that commit with something like this:" >&2
echo "note:" >&2
echo "note:    git update-ref refs/heads/git-annex \$(git cat-file commit git-annex | perl -pe 'if (1 .. /^\$/) { s/^author (.*) \\S* \\S*\$/author \$1 $authordate/; s/^committer (.*) \\S* \\S*\$/committer \$1 $commitdate/ }' | git hash-object -t commit -w --stdin) -m 'amend times'" >&2
echo "note:" >&2
echo "note: you may have to edit the graph if there were multiple" >&2
echo "note: commits.  or filter the \"author date\" and \"commit date\"" >&2
echo "note: from my error stream, and automate the process yourself." >&2
echo "note: you might also want to leave commit date untouched - it's up to you." >&2
echo "note: thanks, i hope this has been helpful. :)" >&2

echo "****** exit git-annex-commit-editmsg ******" >&2
echo >&2
exit 0
