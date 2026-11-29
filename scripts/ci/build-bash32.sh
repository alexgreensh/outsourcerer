#!/usr/bin/env bash
# Build GNU bash 3.2.57 (the /bin/bash macOS ships) into <prefix>, so a Linux cloud lane can run
# the test suites under the same interpreter a Mac does:
#   bash scripts/ci/build-bash32.sh /opt/bash32
#   OSRC_TEST_BASH=/opt/bash32/bin/bash bash plugins/outsourcerer/skills/outsourcerer/scripts/tests/conformance.sh
#
# Fails closed: a missing tool, a failed download, or a tarball whose SHA-256 is not the value
# pinned below stops the script with a non-zero exit before anything is extracted or built.
# The pinned hash cannot be overridden from the environment.
#
# Environment:
#   OSRC_BASH32_URL       download URL (default: ftp.gnu.org). The hash check still applies.
#   OSRC_BASH32_TARBALL   use this local tarball instead of downloading (an offline cache).
#                         The hash check still applies.
#   OSRC_BASH32_CFLAGS    compiler flags (default: -O2 -std=gnu89, which old K&R-era sources need on
#                         modern gcc/clang, where implicit declarations are otherwise errors).
#   OSRC_BASH32_CONFIGURE_ARGS  extra ./configure arguments (e.g. --build=<triplet> on hosts the
#                         2014 config.guess does not know).
# Exit codes: 0 built and verified, 2 usage, 3 missing tool, 4 download failed, 5 hash mismatch,
#             6 build failed, 7 built binary is not bash 3.2.57.
set -euo pipefail

BASH32_VERSION=3.2.57
BASH32_SHA256=3fa9daf85ebf35068f090ce51283ddeeb3c75eb5bc70b1a4a7cb05868bfe06a4
BASH32_URL="${OSRC_BASH32_URL:-https://ftp.gnu.org/gnu/bash/bash-$BASH32_VERSION.tar.gz}"

die() { local rc="$1"; shift; printf 'build-bash32: %s\n' "$*" >&2; exit "$rc"; }
have() { command -v "$1" >/dev/null 2>&1; }

[ "$#" -eq 1 ] && [ -n "$1" ] || die 2 "usage: build-bash32.sh <prefix>"
PREFIX="$1"
case "$PREFIX" in /*) ;; *) PREFIX="$(pwd)/$PREFIX" ;; esac

# Every tool is checked before any network or disk work, so a missing one never leaves a half build.
sha256_of() {   # <file> -> prints the lowercase hex SHA-256
  if have sha256sum; then sha256sum "$1" | awk '{print $1}'
  elif have shasum; then shasum -a 256 "$1" | awk '{print $1}'
  elif have openssl; then openssl dgst -sha256 "$1" | awk '{print $NF}'
  else return 1; fi
}
have sha256sum || have shasum || have openssl || die 3 "missing tool: no sha256sum, shasum or openssl to verify the tarball"
for t in tar gzip make awk; do have "$t" || die 3 "missing tool: $t"; done
CC_BIN="${CC:-}"
if [ -z "$CC_BIN" ]; then
  for c in cc gcc clang; do if have "$c"; then CC_BIN="$c"; break; fi; done
fi
[ -n "$CC_BIN" ] && have "$CC_BIN" || die 3 "missing tool: no C compiler (cc, gcc or clang)"
if [ -z "${OSRC_BASH32_TARBALL:-}" ]; then
  have curl || have wget || die 3 "missing tool: no curl or wget to download $BASH32_URL"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/build-bash32.XXXXXX")" || die 3 "cannot create a work directory"
trap '_rc=$?; rm -rf "$WORK" 2>/dev/null; exit "$_rc"' EXIT   # cleanup never changes the exit code
TARBALL="$WORK/bash-$BASH32_VERSION.tar.gz"

if [ -n "${OSRC_BASH32_TARBALL:-}" ]; then
  [ -f "$OSRC_BASH32_TARBALL" ] || die 4 "OSRC_BASH32_TARBALL is not a file: $OSRC_BASH32_TARBALL"
  cp "$OSRC_BASH32_TARBALL" "$TARBALL" || die 4 "cannot copy $OSRC_BASH32_TARBALL"
else
  echo "build-bash32: downloading $BASH32_URL"
  if have curl; then
    curl -fsSL --retry 3 --connect-timeout 20 -o "$TARBALL" "$BASH32_URL" || die 4 "download failed: $BASH32_URL"
  else
    wget -q -T 20 -t 3 -O "$TARBALL" "$BASH32_URL" || die 4 "download failed: $BASH32_URL"
  fi
fi
[ -s "$TARBALL" ] || die 4 "download produced an empty file: $BASH32_URL"

got="$(sha256_of "$TARBALL")" || die 3 "cannot compute the SHA-256 of $TARBALL"
got="$(printf '%s' "$got" | tr 'A-F' 'a-f')"
if [ "$got" != "$BASH32_SHA256" ]; then
  die 5 "SHA-256 mismatch for bash-$BASH32_VERSION.tar.gz: got $got, pinned $BASH32_SHA256; refusing to build"
fi
echo "build-bash32: SHA-256 verified ($got)"

mkdir "$WORK/src"
tar -xzf "$TARBALL" -C "$WORK/src" --no-same-owner || die 6 "cannot extract the tarball"
SRC="$WORK/src/bash-$BASH32_VERSION"
[ -f "$SRC/configure" ] || die 6 "tarball has no bash-$BASH32_VERSION/configure"

jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
case "$jobs" in ''|*[!0-9]*) jobs=2 ;; esac
(
  cd "$SRC"
  # --without-bash-malloc: bash 3.2's own allocator misbehaves on 64-bit glibc hosts.
  # shellcheck disable=SC2086
  CC="$CC_BIN" CFLAGS="${OSRC_BASH32_CFLAGS:--O2 -std=gnu89}" \
    ./configure --prefix="$PREFIX" --without-bash-malloc --disable-nls ${OSRC_BASH32_CONFIGURE_ARGS:-} > "$WORK/configure.log" 2>&1 \
    || { tail -n 40 "$WORK/configure.log" >&2; exit 1; }
  make -j"$jobs" > "$WORK/make.log" 2>&1 || { tail -n 40 "$WORK/make.log" >&2; exit 1; }
  make install > "$WORK/install.log" 2>&1 || { tail -n 40 "$WORK/install.log" >&2; exit 1; }
) || die 6 "build failed (log tail above)"

ver="$("$PREFIX/bin/bash" -c 'printf %s "$BASH_VERSION"' 2>/dev/null)" || ver=""
case "$ver" in
  "$BASH32_VERSION"*) ;;
  *) die 7 "built $PREFIX/bin/bash reports BASH_VERSION '$ver', expected $BASH32_VERSION" ;;
esac
echo "build-bash32: $PREFIX/bin/bash ($ver)"
