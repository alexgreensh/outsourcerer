#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/clean_env.sh" || exit 1   # settings and load of this machine never decide a result
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_sandbox.sh" || { echo "FAIL: sandbox library" >&2; exit 1; }
osrc_test_sandbox || { echo "FAIL: sandbox" >&2; exit 1; }
# test_build_bash32.sh — scripts/ci/build-bash32.sh fails closed.
#
# Feeds the build script local fake tarballs and a PATH of chosen tools: a tarball whose SHA-256 is
# not the pinned one must stop the script before anything is extracted, configured or installed;
# a missing hash tool, compiler, build tool or downloader must stop it before any work; a failed
# download must stop it. tar/make/cc are stubs that log every call, so "never extracted" is proved
# by an empty log, and the fake tarball's own configure would write a marker if it ever ran.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
B32="$(cd "$SCRIPT_DIR/../../../../../.." 2>/dev/null && pwd)/scripts/ci/build-bash32.sh"
pass=0; fail=0
ok()  { echo "PASS: $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }
if [ ! -f "$B32" ]; then echo "SKIP: build-bash32.sh not in this tree (installed plugin copy)"; echo "RESULT: 0 passed, 0 failed"; exit 0; fi

W="$OSRC_TEST_ROOT/w"; mkdir -p "$W/stubs" "$W/fake/bash-3.2.57"
"$BASH" -n "$B32" && ok "bash -n clean" || bad "bash -n failed"
pin="$(sed -n 's/^BASH32_SHA256=//p' "$B32")"
case "$pin" in *[!0-9a-f]*|'') bad "pinned SHA-256 is not lowercase hex: '$pin'" ;;
  *) [ "${#pin}" -eq 64 ] && ok "pinned SHA-256 is 64 hex digits" || bad "pinned SHA-256 length ${#pin}" ;; esac
grep -q 'OSRC_BASH32_SHA256\|BASH32_SHA256="\${' "$B32" && bad "the pinned hash can be overridden from the environment" \
  || ok "the pinned hash has no environment override"

# A real gzip tarball whose configure leaves a marker: if the script ever extracted and ran it, we see it.
printf '#!/bin/sh\ntouch "%s"\nexit 0\n' "$W/configure-ran" > "$W/fake/bash-3.2.57/configure"
chmod +x "$W/fake/bash-3.2.57/configure"
tar -czf "$W/fake.tar.gz" -C "$W/fake" bash-3.2.57
printf 'not a tarball\n' > "$W/junk.tar.gz"

# Stub build tools that only log; real tools for everything the hash check needs.
for t in tar gzip make cc; do
  printf '#!/bin/sh\nprintf "%s %%s\\n" "$*" >> "%s"\nexit 0\n' "$t" "$W/stub.log" > "$W/stubs/$t"
  chmod +x "$W/stubs/$t"
done
mkpath() {   # <dir> <tool...>: a PATH dir holding the stubs plus links to the named real tools
  local d="$1" t r; shift; rm -rf "$d"; mkdir -p "$d"
  for t in tar gzip make cc; do ln -s "$W/stubs/$t" "$d/$t"; done
  # The system copy first (/bin, /usr/bin): a PATH-level wrapper of the caller's may need its own PATH.
  for t in "$@"; do
    r=""; for c in "/bin/$t" "/usr/bin/$t"; do [ -x "$c" ] && { r="$c"; break; }; done
    [ -n "$r" ] || r="$(type -P "$t" 2>/dev/null)" || r=""
    [ -n "$r" ] && ln -sf "$r" "$d/$t"
  done
}
BASE_TOOLS="awk tr cp mktemp rm mkdir cat getconf"
run32() {   # <pathdir> <prefix> [env...] -> rc in $rc, output in $W/out
  local p="$1" pre="$2"; shift 2
  : > "$W/stub.log"; rm -f "$W/configure-ran"
  env -i HOME="$HOME" TMPDIR="$TMPDIR" PATH="$p" "$@" "$BASH" "$B32" "$pre" > "$W/out" 2>&1 <&-; rc=$?
}
hashtool=""
for h in sha256sum shasum openssl; do command -v "$h" >/dev/null 2>&1 && { hashtool="$h"; break; }; done
[ -n "$hashtool" ] || { bad "no SHA-256 tool on this host to run the mismatch cases"; }
case "$hashtool" in shasum) BASE_TOOLS="$BASE_TOOLS perl" ;; esac   # shasum is a perl script

# 1. Hash mismatch on a local tarball: rc 5, nothing extracted, nothing built, nothing installed.
for f in fake junk; do
  mkpath "$W/p1" $BASE_TOOLS $hashtool
  run32 "$W/p1" "$W/prefix-$f" OSRC_BASH32_TARBALL="$W/$f.tar.gz"
  [ "$rc" -eq 5 ] && grep -q 'SHA-256 mismatch' "$W/out" && grep -q "pinned $pin" "$W/out" && ok "$f tarball: SHA-256 mismatch fails closed (rc=5)" \
    || bad "$f tarball: rc=$rc $(tr '\n' ' ' < "$W/out")"
  [ ! -s "$W/stub.log" ] && [ ! -e "$W/configure-ran" ] && [ ! -e "$W/prefix-$f" ] && ok "$f tarball: nothing extracted, configured or installed" \
    || bad "$f tarball: work happened after a mismatch: $(tr '\n' ' ' < "$W/stub.log") configure-ran=$([ -e "$W/configure-ran" ] && echo yes)"
done

# 2. The download path is checked the same way (file:// URL through the real curl).
if command -v curl >/dev/null 2>&1; then
  mkpath "$W/p2" $BASE_TOOLS $hashtool curl
  run32 "$W/p2" "$W/prefix-dl" OSRC_BASH32_URL="file://$W/fake.tar.gz"
  [ "$rc" -eq 5 ] && [ ! -s "$W/stub.log" ] && [ ! -e "$W/configure-ran" ] && ok "downloaded fake tarball: mismatch fails closed (rc=5)" \
    || bad "downloaded fake tarball: rc=$rc $(tr '\n' ' ' < "$W/out")"
  run32 "$W/p2" "$W/prefix-dl" OSRC_BASH32_URL="file://$W/no-such.tar.gz"
  [ "$rc" -eq 4 ] && grep -q 'download failed' "$W/out" && [ ! -s "$W/stub.log" ] && ok "failed download fails closed (rc=4)" \
    || bad "failed download: rc=$rc $(tr '\n' ' ' < "$W/out")"
else
  echo "SKIP: no curl for the download cases"
fi
mkpath "$W/p2b" $BASE_TOOLS $hashtool
run32 "$W/p2b" "$W/prefix-x" OSRC_BASH32_TARBALL="$W/no-such.tar.gz"
[ "$rc" -eq 4 ] && [ ! -s "$W/stub.log" ] && ok "missing local tarball fails closed (rc=4)" || bad "missing local tarball: rc=$rc"

# 3. Missing tools: each stops the script before any download or build step.
mkpath "$W/p3" $BASE_TOOLS curl          # no sha256sum / shasum / openssl
for h in sha256sum shasum openssl; do rm -f "$W/p3/$h"; done
run32 "$W/p3" "$W/prefix-nohash" OSRC_BASH32_TARBALL="$W/fake.tar.gz"
[ "$rc" -eq 3 ] && grep -q 'missing tool: no sha256sum' "$W/out" && [ ! -s "$W/stub.log" ] && ok "no hash tool fails closed (rc=3)" \
  || bad "no hash tool: rc=$rc $(tr '\n' ' ' < "$W/out")"
mkpath "$W/p4" $BASE_TOOLS $hashtool; rm -f "$W/p4/cc"
run32 "$W/p4" "$W/prefix-nocc" OSRC_BASH32_TARBALL="$W/fake.tar.gz"
[ "$rc" -eq 3 ] && grep -q 'no C compiler' "$W/out" && ok "no C compiler fails closed (rc=3)" || bad "no C compiler: rc=$rc $(tr '\n' ' ' < "$W/out")"
for t in make tar; do
  mkpath "$W/p5" $BASE_TOOLS $hashtool; rm -f "$W/p5/$t"
  run32 "$W/p5" "$W/prefix-no$t" OSRC_BASH32_TARBALL="$W/fake.tar.gz"
  [ "$rc" -eq 3 ] && grep -q "missing tool: $t" "$W/out" && ok "no $t fails closed (rc=3)" || bad "no $t: rc=$rc $(tr '\n' ' ' < "$W/out")"
done
mkpath "$W/p6" $BASE_TOOLS $hashtool     # no curl / wget, no local tarball
run32 "$W/p6" "$W/prefix-nodl"
[ "$rc" -eq 3 ] && grep -q 'no curl or wget' "$W/out" && ok "no downloader fails closed (rc=3)" || bad "no downloader: rc=$rc $(tr '\n' ' ' < "$W/out")"

# 4. Usage.
env -i PATH="$PATH" "$BASH" "$B32" > "$W/out" 2>&1; rc=$?
[ "$rc" -eq 2 ] && grep -q usage "$W/out" && ok "no prefix: usage (rc=2)" || bad "no prefix: rc=$rc"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
