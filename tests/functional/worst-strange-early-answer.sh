#!/usr/bin/env bash

# A machine that answers before it was asked costs its own build, not the client and all the
# other builds in it.

source common.sh
source worst-strange-common.sh

recordAnswers strange-first
# The first answer that comes too early is the one to the upload.
command grep -aq "copying path '.*-builder-strange-first.sh' .*to 'ssh-ng" "$log" \
    || fail "nothing was copied to the machine, so this test would show nothing"

# It plays all answers of the build above at once, and then only listens.
machine player <<'EOF'
cat "$sync/answers"
exec cat > /dev/null
EOF

useFeatures healthy strange
builders="$(uri player) - - 1 1 strange ; $(uri good) - - 1 1 healthy"
buildArgs=(-k)
build 60 early@strange healthy@healthy@6
why=$(reason player)
result "all answers at once: status $status, $seconds s, crashed $(yesNo crashed)," \
    "the build on the healthy machine was done: $(yesNo isBuilt healthy), ${why:-no error}"
checkClient "all answers at once"
wasUsed player || wrong "all answers at once: the strange machine was not asked"
isBuilt healthy || wrong "all answers at once: the build on the healthy machine is lost"
if ! crashed && ! isBuilt early; then
    [[ $status -ne 0 ]] || wrong "all answers at once: status 0, but the output is not there"
    [[ -n $why ]] || wrong "all answers at once: no error that names the machine"
fi

builders="$(uri good) - - 2 1 healthy,strange"
build 60 early@strange healthy@healthy@6
result "next build: status $status"
{ [[ $status -eq 0 ]] && isBuilt early && isBuilt healthy; } || wrong "the next build does not work"

endTest
