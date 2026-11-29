#!/bin/sh
# Expands the TVF decks of this directory on Calibre: for each NAME[@ARG].expected.svrf
# here, writes OUT/NAME[@ARG].expected.svrf, what Calibre's TVF preprocessor writes for
# NAME.tvf [with the TVF argument ARG]. A deck with a `# lrack-parent: P.tvf` line is a file
# P.tvf's SVRF includes: it is expanded inside P's run, and its text is what it echoes
# between `// begin NAME` and `// end NAME`.
#
#   LAYOUTRACK_CALIBRE_HOST=host LAYOUTRACK_CALIBRE_SETUP=/path/setup.csh calibre.sh OUT
#
# The host is reached with ssh; the setup script is sourced there by tcsh. The remote
# directory is removed on exit. `calibre.sh .` (from this directory) re-records the copies.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
out=$(cd "$1" && pwd)
host=${LAYOUTRACK_CALIBRE_HOST:?set LAYOUTRACK_CALIBRE_HOST}
setup=${LAYOUTRACK_CALIBRE_SETUP:?set LAYOUTRACK_CALIBRE_SETUP}
remote=$(ssh "$host" 'mktemp -d /tmp/lrack-tvf.XXXXXX')
script=$(mktemp)
trap 'rm -f "$script"; ssh "$host" "rm -rf $remote"' EXIT

echo "source $setup >& /dev/null" > "$script"
echo "cd $remote" >> "$script"
for f in "$here"/*.expected.svrf; do
    name=$(basename "$f" .expected.svrf)
    deck=${name%%@*}
    parent=$(sed -n 's/^# lrack-parent: *//p' "$here/$deck.tvf")
    if [ -n "$parent" ]; then
        echo "calibre -drc -hier $parent >& $name.log" >> "$script"
    elif [ "$deck" != "$name" ]; then
        echo "calibre -E $name.expected.svrf -tvfarg ${name#*@} $deck.tvf >& $name.log" >> "$script"
    else
        echo "calibre -E $name.expected.svrf $deck.tvf >& $name.log" >> "$script"
    fi
done
scp -q "$here"/*.tvf "$here"/*.tcl "$host:$remote/"
scp -q "$script" "$host:$remote/run.csh"
ssh "$host" "tcsh $remote/run.csh"
for f in "$here"/*.expected.svrf; do
    name=$(basename "$f" .expected.svrf)
    if grep -q '^# lrack-parent:' "$here/${name%%@*}.tvf"; then
        ssh "$host" "cat $remote/$name.log" |
            awk -v b="// begin $name" -v e="// end $name" '$0 == b { on = 1 } on { print } $0 == e && on { exit }' \
            > "$out/$name.expected.svrf"
    else
        scp -q "$host:$remote/$name.expected.svrf" "$out/"
    fi
done
