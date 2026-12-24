#!/usr/bin/env bash

# A machine that sends garbage instead of a hello is passed over, and the error says what
# came. Garbage after the hello makes the build fail with a clear error.

source common.sh
source worst-strange-common.sh

recordAnswers strange-first

# passedOver NAME TEXT: the machine NAME cannot be used, so its build goes to the other
# machine. The error has TEXT in it.
passedOver() {
    local why
    builders="$(uri "$1") - - 1 2 ; $(uri good) - - 1 1"
    build 60 "strange-$1"
    why=$(reason "$1")
    result "$1: status $status, $seconds s, $why"
    checkClient "$1"
    [[ $status -eq 0 ]] || wrong "$1: status $status"
    wasUsed "$1" || wrong "$1: the machine was not asked"
    { wasUsed good && isBuilt "strange-$1"; } || wrong "$1: not built on the other machine"
    [[ $why == *"$2"* ]] || wrong "$1: the error does not say '$2'"
}

# What a shell prints at the login if its start file has an `echo` in it.
machine greeting <<'EOF'
echo "Welcome to strange. Have a nice day."
exec nix-daemon "$@"
EOF
passedOver greeting "Welcome to strange"

machine no-account <<'EOF'
echo "This account is currently not available."
exit 1
EOF
passedOver no-account "This account is currently not available"

machine web-server <<'EOF'
printf 'HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n'
EOF
passedOver web-server "400 Bad Request"

# It waits for an answer until the client closes the connection.
machine prompt <<'EOF'
printf 'Password: '
cat > /dev/null
EOF
passedOver prompt "Password"

machine zeros <<'EOF'
head -c 64 /dev/zero
EOF
passedOver zeros "protocol mismatch"

machine random <<'EOF'
head -c 65536 /dev/urandom
EOF
passedOver random "protocol mismatch"
if [[ $(wc -c < "$log") -gt 60000 ]]; then
    weak "random: all 65536 bytes are in the error text, so they go to the terminal of the user"
fi

# The right magic number, and then an impossible version, number or length.
magic=$((0x6478696f))
protocol=$((1 << 8 | 38))
{ num "$magic"; num $((9 << 8)); } > "$sync/other-version"
{ num "$magic"; num $((1 << 8 | 5)); } > "$sync/old-version"
{ num "$magic"; num "$protocol"; num $((1 << 40)); } > "$sync/many-features"
{ num "$magic"; num "$protocol"; num 1; num $((1 << 62)); } > "$sync/long-text"
# A complete hello, but it ends with an error: no features, the name of the version,
# trusted, `STDERR_ERROR`, and the error with no place and no traces.
{
    num "$magic"; num "$protocol"; num 0; str strange; num 1
    num $((0x63787470)); str Error; num 0; str Error; str "no room for you"; num 0; num 0
} > "$sync/no-room"
# It stays a moment, as the client writes something too after the first answer.
machine message <<'EOF'
cat "$sync/${0##*/}"
exec sleep 1
EOF
for name in other-version old-version many-features long-text no-room; do
    ln -s message "$machines/$name"
done
passedOver other-version "protocol version not supported"
passedOver old-version "too old"
passedOver many-features "disconnected unexpectedly"
passedOver long-text "disconnected unexpectedly"
passedOver no-room "no room for you"

# The same, but it does not wait for what the client still has to say.
machine no-room-and-gone <<'EOF'
exec cat "$sync/no-room"
EOF
passedOver no-room-and-gone ""
if [[ $(reason no-room-and-gone) != *"no room for you"* ]]; then
    weak "no-room-and-gone: the machine said why, but the user does not get to read it"
fi

machine stays <<'EOF'
echo "Welcome to strange. Have a nice day."
exec sleep 15
EOF
passedOver stays "Welcome to strange"
if [[ $seconds -ge 14 ]]; then
    weak "stays: the client knew at once that this is no daemon, but it waited $seconds s until the machine closed"
fi

# Garbage without an end, 100 MB of it.
machine endless <<'EOF'
for _ in $(seq 100); do
    head -c 1000000 /dev/zero | tr '\0' x
    sleep 0.05
done
touch "$sync/endless-sent"
exec sleep 1000
EOF

# In MB, or 0 if the system does not tell. The client is the only child of `timeout`.
clientMemory() {
    local pid memory
    pid=$(cat "/proc/$clientPid/task/$clientPid/children" 2> /dev/null) || true
    memory=$(awk '/^VmRSS/ { print int($2 / 1024) }' "/proc/${pid// /}/status" 2> /dev/null) || true
    echo "${memory:-0}"
}

builders="$(uri endless) - - 1 2 ; $(uri good) - - 1 1"
startBuild 120 endless-a endless-b
while [[ ! -e $sync/endless-sent && $((SECONDS - began)) -lt 60 ]] && kill -0 "$clientPid" 2> /dev/null; do
    sleep 0.2
done
sleep 1
if kill -0 "$clientPid" 2> /dev/null; then
    memory=$(clientMemory)
    result "endless: 100 MB sent: $(yesNo test -e "$sync/endless-sent"), the client has $memory MB of memory"
    [[ $memory -lt 100 ]] || weak "endless: the client keeps everything that the machine sends, without a limit"
    if ! isBuilt endless-a && ! isBuilt endless-b; then
        wrong "endless: it held up the build on the other machine"
    fi
    stopBuild endless
else
    # Fine too: then there is a limit, and the other machine got the build.
    waitForBuild
    result "endless: the client did not read on, status $status after $seconds s"
fi
checkClient endless

# The real hello, and then garbage. Another machine is not tried any more.
machine after-hello <<'EOF'
exec > >(dd bs=1 count="$(< "$sync/hello")" status=none; yes "strange garbage" | head -c 4096)
exec nix-daemon "$@"
EOF
builders="$(uri after-hello) - - 1 2 ; $(uri good) - - 1 1"
build 60 strange-after-hello
why=$(reason after-hello)
result "after-hello: status $status, $seconds s, other machine $(yesNo wasUsed good), $why"
checkClient after-hello
if [[ $status -eq 0 ]]; then
    isBuilt strange-after-hello || wrong "after-hello: status 0, but the output is not there"
else
    [[ -n $why ]] || wrong "after-hello: no error that names the machine"
fi

builders="$(uri good) - - 3 1"
build 60 strange-after-hello endless-a endless-b
result "next build: status $status"
[[ $status -eq 0 ]] || wrong "the next build does not work"

endTest
