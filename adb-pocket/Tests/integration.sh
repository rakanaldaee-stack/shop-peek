#!/bin/bash
# Runs the engine against a booted Android emulator, tapping its prompts with the real adb.
CLI=$1; API=$2; OUT=$3; mkdir -p "$OUT"; FAILS=0
ok() { echo "PASS  $1"; }
bad() { echo "FAIL  $1"; FAILS=$((FAILS+1)); }
check() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2"; fi; }
dump() { adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1; adb shell cat /sdcard/ui.xml | tr -d '\r'; }
tap() { # tap the first node whose text or id matches $1
  local b; b=$(dump | tr '>' '\n' | grep -iE "$1" | grep -oE 'bounds="\[[0-9]+,[0-9]+\]\[[0-9]+,[0-9]+\]"' | head -1 | grep -oE '[0-9]+' | tr '\n' ' ')
  [ -z "$b" ] && return 1; set -- $b; adb shell input tap $((($1+$3)/2)) $((($2+$4)/2)); }
adb wait-for-device; adb root >/dev/null 2>&1; sleep 3; adb wait-for-device
adb shell settings put system screen_off_timeout 1800000; adb shell input keyevent 82
SECURE=$(adb shell getprop ro.adb.secure | tr -d "\r"); echo "secure=$SECURE release=$(adb shell getprop ro.build.version.release)"
$CLI keygen key.pem

echo "--- first connection, with the prompt"
$CLI run key.pem 127.0.0.1 5555 "shell:echo hello" > "$OUT/first.txt" 2> "$OUT/first.err" & P=$!
for i in 1 2 3 4 5 6 7 8; do sleep 2; kill -0 $P 2>/dev/null || break; tap 'text="(always allow|allow from)' ; tap 'text="(allow|ok)"' && echo "tapped allow"; done
wait $P; cat "$OUT/first.err"; grep -q hello "$OUT/first.txt"; check $? "authorize and run a command"
timeout 20 $CLI run key.pem 127.0.0.1 5555 "shell:getprop ro.product.model" 2>"$OUT/second.err" | grep -q .; check $? "second connection"
[ "$SECURE" = 1 ] && { grep -q PROMPT "$OUT/first.err"; check $? "device asked for permission"; }
grep -q PROMPT "$OUT/second.err" && bad "should not prompt twice" || ok "no second prompt"

run() { timeout 60 $CLI run key.pem 127.0.0.1 5555 "$1" 2>/dev/null; }
run "exec:screencap -p" > "$OUT/shot.png"; file "$OUT/shot.png" | grep -q "PNG image"; check $? "screenshot"
run "shell:pm list packages -3" > "$OUT/third.txt"; run "shell:pm list packages -s" > "$OUT/system.txt"; grep -q "package:com.android.settings" "$OUT/system.txt"; check $? "package list"
run 'shell:p='"'com.android.settings'"'; for c in LAUNCHER LEANBACK_LAUNCHER; do a=$(cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.$c $p 2>/dev/null | tail -n 1); case "$a" in android/*) ;; */*) am start -n "$a"; exit;; esac; done; monkey -p $p -c android.intent.category.LAUNCHER -c android.intent.category.LEANBACK_LAUNCHER 1' | tee "$OUT/open.txt"
sleep 4; adb shell dumpsys activity activities | grep -iE "resumedactivity" | grep -q com.android.settings; check $? "open an app"
run "shell:wm size" | tee "$OUT/size.txt"; run "shell:dumpsys window displays | grep -m1 cur=" | tee "$OUT/cur.txt"
run "shell:seq 1 200000" | tr -d '\r' | md5sum > a; seq 1 200000 | md5sum > b; cmp -s a b; check $? "1.3 MB of output arrives intact"
$CLI tty key.pem 127.0.0.1 5555 'echo $((40+2))' 2>/dev/null | tee "$OUT/tty.txt" | grep -q 42; check $? "interactive shell"
head -c 7000001 /dev/urandom > blob; $CLI push key.pem 127.0.0.1 5555 blob /data/local/tmp/blob; check $? "push 7 MB"
[ "$(adb shell md5sum /data/local/tmp/blob | cut -c1-32)" = "$(md5sum blob | cut -c1-32)" ]; check $? "pushed file is identical"
$CLI push key.pem 127.0.0.1 5555 blob /nope/blob 2>&1 | tail -1 | tee "$OUT/pushfail.txt"; grep -q "rc=0" "$OUT/pushfail.txt" && bad "push to a bad path must fail" || ok "push error is reported"
(sleep 2; for i in 1 2 3; do adb shell input swipe 300 900 300 200 200; adb shell input keyevent 3; sleep 1; done) &
run "exec:screenrecord --output-format=h264 --size 720x1280 --time-limit 8 -" > "$OUT/video.h264"; wait; ls -l "$OUT/video.h264"
command -v ffprobe >/dev/null && ffprobe -v error -count_frames -show_entries stream=codec_name,width,height,nb_read_frames -of csv "$OUT/video.h264"
[ "$(stat -c%s "$OUT/video.h264")" -gt 5000 ]; check $? "live video stream"
run "shell:screenrecord --help" > "$OUT/srhelp.txt"

if [ "$API" -ge 30 ]; then
  echo "--- wireless debugging with a pairing code"
  $CLI keygen new.pem
  [ "$SECURE" = 1 ] || { adb shell settings put global adb_wifi_enabled 1; sleep 4; tap 'text="always allow'; tap 'text="allow"'; sleep 2; }
  if [ "$SECURE" = 1 ]; then
    show() { echo "[$1] $(adb shell dumpsys activity activities | grep -m1 -i resumedactivity | tr -d '\r') :: $(dump | grep -oE 'text="[^"]+"' | tr '\n' ' ' | cut -c1-1200)"; }
    seek() { for i in $(seq 20); do tap "$1" && return 0; adb shell input swipe 500 1300 500 700 600; sleep 1; done; return 1; }
    adb shell am start -W -a android.settings.DEVICE_INFO_SETTINGS; sleep 6; show about
    seek 'text="build number"'; sleep 1; show build
    B=$(dump | tr '>' '\n' | grep -i 'text="build number"' | grep -oE 'bounds="[^"]+"' | grep -oE '[0-9]+' | tr '\n' ' '); set -- $B
    [ -n "$2" ] && adb shell "for i in 1 2 3 4 5 6 7 8; do input tap $((($1+$3)/2)) $((($2+$4)/2)); done"
    sleep 2; echo "dev=$(adb shell settings get global development_settings_enabled)"
    adb shell am start -W -a android.settings.APPLICATION_DEVELOPMENT_SETTINGS; sleep 6; show dev
    seek 'text="wireless debugging"'; sleep 5; show wireless
    adb shell getprop service.adb.tls.port | grep -q . || { tap 'text="use wireless debugging"'; sleep 4; show toggled; }
    tap 'text="always allow'; tap 'text="allow"'; sleep 4; show allowed
  else
    adb shell am start -n com.android.settings/.SubSettings --es ':settings:show_fragment' com.android.settings.development.WirelessDebuggingFragment; sleep 5
  fi
  dump > "$OUT/wd.xml"; tap 'text="pair device with pairing code"'; sleep 4; dump > "$OUT/pair.xml"
  adb exec-out screencap -p > "$OUT/pair.png"
  CODE=$(grep -oE 'text="[0-9]{6}"' "$OUT/pair.xml" | grep -oE '[0-9]{6}' | head -1)
  PORT=$(grep -oE 'text="[0-9.]+:[0-9]+"' "$OUT/pair.xml" | tail -1 | grep -oE '[0-9]+"' | tr -d '"')
  TLS=$(adb shell getprop service.adb.tls.port | tr -d '\r'); [ -z "$TLS" ] && TLS=$(grep -ohE 'text="[0-9.]+:[0-9]+"' "$OUT/wd.xml" | head -1 | grep -oE '[0-9]+"' | tr -d '"'); echo "code=$CODE pairport=$PORT tls=$TLS"
  adb emu redir add tcp:6001:$PORT; adb emu redir add tcp:6002:$TLS
  if [ "$SECURE" = 1 ]; then
    $CLI run new.pem 127.0.0.1 6002 "shell:echo no" > "$OUT/refused.txt" 2>&1; [ $? = 2 ]; check $? "unpaired key is refused"; cat "$OUT/refused.txt"
  fi
  $CLI pair new.pem 127.0.0.1 6001 "$CODE" | tee "$OUT/pair.txt"; grep -q "rc=0 guid=adb-" "$OUT/pair.txt"; check $? "pair with the code"
  sleep 2; $CLI run new.pem 127.0.0.1 6002 "shell:echo tls-ok" 2>&1 | tee "$OUT/tls.txt"; grep -q "^tls-ok" "$OUT/tls.txt"; check $? "secure connection after pairing"
  for i in 1 2 3 4 5; do $CLI run new.pem 127.0.0.1 6002 "shell:echo again-$i" 2>&1 | tail -1; echo "port now $(adb shell getprop service.adb.tls.port)"; done
  $CLI push new.pem 127.0.0.1 6002 blob /data/local/tmp/blob2; check $? "push over the secure connection"
  [ "$(adb shell md5sum /data/local/tmp/blob2 | cut -c1-32)" = "$(md5sum blob | cut -c1-32)" ]; check $? "secure push is identical"
  tap 'text="cancel"'; sleep 1; tap 'text="pair device with pairing code"'; sleep 4; dump > "$OUT/pair2.xml"
  PORT=$(grep -oE 'text="[0-9.]+:[0-9]+"' "$OUT/pair2.xml" | tail -1 | grep -oE '[0-9]+"' | tr -d '"'); adb emu redir add tcp:6003:$PORT
  $CLI pair new.pem 127.0.0.1 6003 000000 | tee "$OUT/wrong.txt"; grep -q "rc=4" "$OUT/wrong.txt"; check $? "wrong code gives a clear error"
fi
echo "failures: $FAILS"; exit $((FAILS>0))
