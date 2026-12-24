#!/usr/bin/env bash

# One odd message between the answers of a machine is ignored, or it costs this build. It
# does not cost the client.

source common.sh
source worst-strange-common.sh

recordAnswers strange-first

# The message with the name of the machine comes right after the hello, and then everything
# goes on as always.
machine odd <<'EOF'
exec > >(dd bs=1 count="$(< "$sync/hello")" status=none; cat "$sync/${0##*/}"; exec cat)
exec nix-daemon "$@"
EOF

# oddMessage ignored|fails NAME < MESSAGE
oddMessage() {
    local why
    cat > "$sync/$2"
    ln -s odd "$machines/$2"
    builders="$(uri "$2") - - 1 1"
    build 60 "strange-$2"
    why=$(reason "$2")
    result "$2: status $status, $seconds s, crashed $(yesNo crashed), ${why:-no error}"
    checkClient "$2"
    if crashed; then
        return
    elif [[ $status -eq 0 ]]; then
        isBuilt "strange-$2" || wrong "$2: status 0, but the output is not there"
    else
        [[ $1 == fails ]] || wrong "$2: this message could be ignored, but the build fails"
        [[ -n $why ]] || wrong "$2: no error that names the machine"
    fi
}

msgNext=$((0x6f6c6d67))
msgRead=$((0x64617461))
msgWrite=$((0x64617416))
msgStart=$((0x53545254))
msgStop=$((0x53544f50))
msgResult=$((0x52534c54))
logLine=101
progress=105
unknown=120

# A result: the activity it belongs to, its type, and the number of values. Each value has
# a type: 0 is a number, 1 is a text.
oddMessage ignored line-that-is-a-number \
    < <(num $msgResult; num 1; num $logLine; num 1; num 0; num 5)
oddMessage ignored line-with-two-texts \
    < <(num $msgResult; num 1; num $logLine; num 2; num 1; str one; num 1; str two)
oddMessage ignored progress-without-numbers < <(num $msgResult; num 1; num $progress; num 0)
oddMessage ignored unknown-result < <(num $msgResult; num 1; num $unknown; num 0)
# An activity: its number, how important it is, its type, a text, the values, its parent.
oddMessage ignored unknown-activity \
    < <(num $msgStart; num 7; num 99; num $unknown; str "strange work"; num 0; num 12345)
oddMessage ignored end-without-start < <(num $msgStop; num 12345)
oddMessage ignored text-without-end \
    < <(num $msgNext; str "$(printf 'red \033[31m, a bell \a and no end')")
oddMessage fails wants-data < <(num $msgRead; num 100)
oddMessage fails sends-data < <(num $msgWrite; str "nobody asked for this")
oddMessage fails unknown-value < <(num $msgResult; num 1; num $logLine; num 1; num 7)
oddMessage fails unknown-message < <(num 12345)
oddMessage ignored line-without-text < <(num $msgResult; num 1; num $logLine; num 0)

builders="$(uri good) - - 12 1"
build 60 strange-wants-data strange-sends-data strange-unknown-value strange-unknown-message \
    strange-line-without-text
result "next build: status $status"
[[ $status -eq 0 ]] || wrong "the next build does not work"

endTest
