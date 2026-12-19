#!/usr/bin/env bash
# Copyright (c) 2026 Jody Scott
# SPDX-License-Identifier: Apache-2.0
#
# Tests deploy/public-roots.sh (tacplus-dev/tacplus#1300) in a copy of the tree, a git repository of its own:
# --check passes on the committed file and fails on a tampered, hand-edited, reordered, missing or extra root, on a
# header without the export's sha256, and on more than the operator's bounds; an expired root fails only when the
# file differs from the base and warns otherwise (and when there is no base), and one expiring within 365 days warns.
# Every case runs at a fixed time, 2026-12-19, unless it sets its own: the real date never fails it. Generation from an export
# writes what --check accepts and refuses a listed root that is missing, misnamed or expired. Needs bash, git,
# GNU date and openssl.
#
#   deploy/public-roots_test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FAIL $1"; failures=$((failures + 1)); }
ok() { echo "ok   $1"; }

tree=$work/tree
pem=$tree/deploy/bootstrap/public-roots.pem
mkdir -p "$tree/deploy/bootstrap"
cp "$here/deploy/public-roots.sh" "$here/deploy/public-roots.list" "$tree/deploy/"
git -C "$tree" init -q
git -C "$tree" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m before
before=$(git -C "$tree" rev-parse HEAD)
cp "$here/deploy/bootstrap/public-roots.pem" "$pem"
git -C "$tree" add -A
git -C "$tree" -c user.name=t -c user.email=t@example.invalid commit -q -m roots
export PUBLIC_ROOTS_BASE=HEAD
epoch() { date -u -d "$1" +%s; }
export PUBLIC_ROOTS_NOW=$(epoch 2026-12-19)
real=$(cat "$pem")
restore() { printf '%s\n' "$real" >"$pem"; }
check() { out=$("$tree/deploy/public-roots.sh" --check 2>&1); status=$?; }
passes() { check; if [ "$status" -eq 0 ]; then ok "$1"; else fail "$1: $out"; fi; }
fails() { # NAME PATTERN
  check
  if [ "$status" -ne 0 ] && grep -q -- "$2" <<<"$out"; then ok "$1"; else fail "$1: status $status: $out"; fi
}

passes "the committed file"
grep -q '^WARN' <<<"$out" && fail "the committed file warns: $out" || ok "the committed file has nothing expiring within a year"
[ "$(grep -c '^-----BEGIN CERTIFICATE-----$' "$pem")" = 4 ] && ok "the committed file holds four roots" ||
  fail "the committed file holds $(grep -c BEGIN "$pem") roots"

# Tampering: one character of GTS Root R1's body changed (to another valid base64 character).
awk '/^-----BEGIN/ && !n++ {print; getline; c = substr($0, 40, 1); print substr($0, 1, 39) (c == "A" ? "B" : "A") substr($0, 41); next} 1' \
  <<<"$real" >"$pem"
fails "a tampered root" 'FAIL public-roots'
restore

sed -i 's/^# GTS Root R4, sha256/# GTS Root R4 (edited), sha256/' "$pem"
fails "a hand-edited comment" 'is not what deploy/public-roots.sh writes'
restore
printf '%s\n\n# stray\n' "$real" >"$pem"
fails "an extra comment line" 'is not what deploy/public-roots.sh writes'
restore
sed -i 's/$/\r/' "$pem"
fails "CRLF line ends" 'FAIL public-roots'
restore
sed -i '2s/sha256 .*/sha256 unknown/' "$pem"
fails "a header without the export's sha256" "line 2 does not name the export's sha256"
restore

# Reordered: the list's order is the file's.
blocks() { awk -v want="$1" '/^# /&&/sha256 [0-9A-F][0-9A-F]:/{n++} n==want' <<<"$real"; }
{ sed -n '1,4p' <<<"$real"; for b in 2 1 3 4; do echo; blocks "$b" | sed '/^$/d'; done; } >"$pem"
fails "reordered roots" 'is not what deploy/public-roots.sh writes'
{ sed -n '1,4p' <<<"$real"; for b in 1 2 3; do echo; blocks "$b" | sed '/^$/d'; done; } >"$pem"
fails "a missing root" 'lacks ISRG Root X2'
restore

# An extra root, not allowlisted, rendered as the script would.
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$work/extra.key" -out "$work/extra.pem" \
  -subj "/CN=Extra Root" -days 3650 2>/dev/null
extra_fp=$(openssl x509 -in "$work/extra.pem" -noout -fingerprint -sha256 | cut -d= -f2)
{ printf '%s\n\n# Extra Root, sha256 %s, expires 2036-01-01; nowhere\n' "$real" "$extra_fp"; cat "$work/extra.pem"; } >"$pem"
fails "a root not in the list" "Extra Root ($extra_fp), not in deploy/public-roots.list"
# A listed root under another name.
cp "$tree/deploy/public-roots.list" "$work/list"
sed -i 's/\tGTS Root R4\t/\tGTS Root R9\t/' "$tree/deploy/public-roots.list"
restore
fails "a root listed under another name" 'is GTS Root R4, listed as GTS Root R9'
cp "$work/list" "$tree/deploy/public-roots.list"
# Not one certificate.
printf '%s\n\n-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n' "$real" >"$pem"
fails "a block that is not a certificate" 'is not one certificate'
restore

# Expiry. GTS Root R1 and R4 expire on 2036-06-22: in 2037 they have expired.
expired=$(epoch 2037-01-01)
PUBLIC_ROOTS_NOW=$expired check
[ "$status" -eq 0 ] && grep -q '^WARN public-roots: GTS Root R1 .* expired on 2036-06-22' <<<"$out" &&
  ok "an expired root in a file this change does not touch warns, and passes" || fail "expired, unchanged: $status: $out"
PUBLIC_ROOTS_NOW=$expired PUBLIC_ROOTS_BASE=$before check
[ "$status" -ne 0 ] && grep -q 'FAIL public-roots: GTS Root R1 .* expired on 2036-06-22, and this change touches' <<<"$out" &&
  ok "an expired root in a file this change adds fails" || fail "expired, changed: $status: $out"
git -C "$tree" rm -q --cached deploy/bootstrap/public-roots.pem
git -C "$tree" -c user.name=t -c user.email=t@example.invalid commit -q -m untrack
PUBLIC_ROOTS_NOW=$expired check
[ "$status" -ne 0 ] && grep -q 'expired on 2036-06-22, and this change touches' <<<"$out" &&
  ok "an expired root in a file not yet committed fails" || fail "expired, untracked: $status: $out"
git -C "$tree" add deploy/bootstrap/public-roots.pem
git -C "$tree" -c user.name=t -c user.email=t@example.invalid commit -q -m retrack
PUBLIC_ROOTS_NOW=$expired PUBLIC_ROOTS_BASE=no-such-ref check
[ "$status" -eq 0 ] && grep -q '^WARN public-roots: GTS Root R1 .* no-such-ref has no merge base here' <<<"$out" &&
  ok "an expired root warns, and passes, when the base cannot be resolved" || fail "expired, no base: $status: $out"
PUBLIC_ROOTS_NOW=$(epoch 2036-01-01) check
[ "$status" -eq 0 ] && grep -q '^WARN public-roots: GTS Root R4 .* expires on 2036-06-22, within 365 days' <<<"$out" &&
  ! grep -q 'DigiCert' <<<"$out" && ok "a root expiring within 365 days warns, and passes" || fail "expiring: $status: $out"

# The operator's bounds: 16,384 bytes (six RSA-4096 roots more, ten in all), then 17 roots.
cp "$work/list" "$work/list.rsa"
{ printf '%s\n' "$real"; for i in $(seq 6); do
  openssl req -x509 -newkey rsa:4096 -nodes -keyout "$work/rk$i" -out "$work/rc$i" -subj "/CN=Big Root $i" -days 3650 2>/dev/null
  fp=$(openssl x509 -in "$work/rc$i" -noout -fingerprint -sha256 | cut -d= -f2)
  printf '%s\tBig Root %s\tnowhere\n' "$fp" "$i" >>"$tree/deploy/public-roots.list"
  cat "$work/rc$i"; done; } >"$work/big-export.pem"
"$tree/deploy/public-roots.sh" "$work/big-export.pem" >/dev/null 2>&1 && check
[ "$status" -ne 0 ] && grep -q "more than the operator's 16,384 bytes" <<<"$out" && ! grep -q "16 roots" <<<"$out" &&
  ok "more than the operator's 16,384 bytes fails" || fail "16,384 bytes: $status: $out"
cp "$work/list.rsa" "$tree/deploy/public-roots.list"
restore
for i in $(seq 13); do
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$work/k$i" -out "$work/c$i" \
    -subj "/CN=Root $i" -days 3650 2>/dev/null
  printf '%s\tRoot %s\tnowhere\n' "$(openssl x509 -in "$work/c$i" -noout -fingerprint -sha256 | cut -d= -f2)" "$i" \
    >>"$tree/deploy/public-roots.list"
done

# Generation, from a synthetic export: the committed roots, the 13 above and the extra root, in another order.
{ cat "$work/extra.pem"; for i in $(seq 13); do cat "$work/c$i"; done; grep -v '^#' <<<"$real" | sed '/^$/d'; } >"$work/export.pem"
"$tree/deploy/public-roots.sh" "$work/export.pem" >/dev/null 2>&1 && check
[ "$status" -ne 0 ] && grep -q "more than the operator's 16 roots" <<<"$out" &&
  ok "more than the operator's 16 roots fails" || fail "17 roots: $status: $out"
cp "$work/list" "$tree/deploy/public-roots.list"
rm -f "$pem"
fails "no file" 'no deploy/bootstrap/public-roots.pem'
if "$tree/deploy/public-roots.sh" "$work/export.pem" >/dev/null 2>&1; then
  sha=$(sha256sum "$work/export.pem" | cut -d' ' -f1)
  [ "$(sed '2s/sha256 .*//' "$pem")" = "$(sed '2s/sha256 .*//' <<<"$real")" ] && grep -q "^# Source: .*, sha256 $sha$" "$pem" &&
    ok "generation writes the committed roots, in list order, with the export's sha256" ||
    fail "generation: $(diff <(sed '2s/sha256 .*//' <<<"$real") <(sed '2s/sha256 .*//' "$pem"))"
  passes "a generated file"
else fail "generation from an export holding every listed root"; fi
restore
grep -v '^#' <<<"$real" | sed '/^$/d' | awk '/BEGIN/{n++} n!=4' >"$work/short.pem"
out=$("$tree/deploy/public-roots.sh" "$work/short.pem" 2>&1) && fail "generated without ISRG Root X2" ||
  { grep -q 'ISRG Root X2 (.*) is not in' <<<"$out" && ok "generation refuses a listed root missing from the export" ||
    fail "missing from export: $out"; }
sed -i 's/\tGTS Root R4\t/\tGTS Root R9\t/' "$tree/deploy/public-roots.list"
out=$("$tree/deploy/public-roots.sh" "$work/export.pem" 2>&1) && fail "generated a misnamed root" ||
  { grep -q 'is GTS Root R4, not GTS Root R9' <<<"$out" && ok "generation refuses a root listed under another name" ||
    fail "misnamed: $out"; }
cp "$work/list" "$tree/deploy/public-roots.list"
out=$(PUBLIC_ROOTS_NOW=$expired "$tree/deploy/public-roots.sh" "$work/export.pem" 2>&1) && fail "generated an expired root" ||
  { grep -q 'GTS Root R1 (.*) has expired' <<<"$out" && ok "generation refuses an expired root" || fail "expired: $out"; }
[ "$(cat "$pem")" = "$real" ] && ok "a refused generation leaves the file as it was" || fail "a refused generation changed the file"

[ "$failures" = 0 ] || { echo "$failures failed"; exit 1; }
