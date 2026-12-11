#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/lib_scratch.sh" || exit 1
# test_perm_ask_tokens.sh — `--perm safe` ask rules match a flag only as its own word.
#
# Each row runs a command through every generated ask rule with bash's [[ == glob ]], which
# treats `*` as "any characters, spaces included" like Claude Code's Bash(...) wildcard, and
# matches the WHOLE command string (the stricter reading: a pipe does not split it).
# A backslash in a rule is literal (Claude rules only know `*`), so it is escaped before matching.
# ASK rows are the dangerous forms that must still prompt; RUN rows are harmless commands
# that must not (the first three stopped real lanes on 2026-12-11).
# Run: bash test_perm_ask_tokens.sh
set -uo pipefail
LIB="$(cd "$(dirname "$0")/.." && pwd)/lib/perm.sh"
bash -n "$LIB" || { echo "FAIL: bash -n lib/perm.sh"; exit 1; }
T="$(mktemp -d "${TMPDIR%/}/osrc-permask.XXXXXX")" || { echo "FAIL: cannot create scratch directory"; exit 1; }; trap 'rm -rf "$T"' EXIT
export HOME="$T/home"; mkdir -p "$HOME"
. "$LIB"
pass=0; fail=0
PATS=(); while IFS= read -r p; do PATS+=("$p"); done < <(_osrc_perm_ask_patterns)
[ "${#PATS[@]}" -gt 30 ] || { echo "FAIL: only ${#PATS[@]} ask patterns generated"; exit 1; }
# Class gate: no rule may start with a bare `*` (matches flag text inside any quoted
# argument) or glue a wildcard straight onto a flag's leading dash (`*-f*`, substring).
_shape=0
for p in "${PATS[@]}"; do
  case "$p" in 'Bash(*'*|*'*-'*|*'*+'*) echo "FAIL: substring-shaped ask rule $p"; _shape=1 ;; esac
done
[ "$_shape" = 0 ] && { echo "PASS: no leading-* or *-flag ask rule"; pass=$((pass+1)); } || fail=$((fail+1))
asks() { local p g; for p in "${PATS[@]}"; do g="${p#Bash(}"; g="${g%)}"; g="${g//\\/\\\\}"; [[ "$1" == $g ]] && { HIT="$p"; return 0; }; done; return 1; }
row() { # row ASK|RUN <command>
  HIT=''
  if asks "$2"; then got=ASK; else got=RUN; fi
  if [ "$got" = "$1" ]; then echo "PASS: $1  $2"; pass=$((pass+1))
  else echo "FAIL: want $1 got $got  $2 ${HIT:+(rule $HIT)}"; fail=$((fail+1)); fi
}
while IFS='	' read -r want cmd; do [ -n "$want" ] && row "$want" "$cmd"; done <<'TABLE'
RUN	tail -3 lib/devin-free.sh
RUN	echo syntax-ok
RUN	ps -eo pid,etime,command | grep -E 'claude|devin'
RUN	tail -n 20 build-fix.log
RUN	tail -5 /var/log/x-file.log
RUN	bash -n x.sh && echo spend-ok
RUN	./outsourcerer.sh run cc --spend-ok "task"
RUN	ps -p 123 -o etime
RUN	ps aux
RUN	ps -o etime= -p 146
RUN	sed -n 's/ --out/x/p' notes.md
RUN	grep -n ' --out' lib/x.sh
RUN	echo 'try --watch or -exec later'
RUN	grep -rn -- ' -delete' docs/
RUN	rg ' --pdb' tests/
RUN	cat <<< 'find . -ok rm'
RUN	ps -ax | grep -E foo
RUN	ps -eo pid | grep -E 'a|b' | head -3
RUN	ps -eo pid,comm
RUN	git diff --no-ext-diff
RUN	find . -name '*-delete*.sh'
RUN	ls docker-exec-wrapper
RUN	cat tests/test-output.txt
RUN	fd foo src/x-ray
RUN	git grep -n FOO-OK
RUN	go build ./cmd/oauth-okta
RUN	eslint src/no-fix-needed.js
RUN	lsof -i :8080
RUN	rg pattern lib/pre-commit.sh
ASK	tail -f build.log
ASK	tail -n 50 -f build.log
ASK	tail -F app.log
ASK	tail --follow=name app.log
ASK	find . -name '*.tmp' -delete
ASK	find . -type f -exec rm {} \;
ASK	find . -execdir sh -c x {} +
ASK	find . -ok rm {} \;
ASK	find . -okdir rm {} \;
ASK	find . -fprint /tmp/out
ASK	find . -fls /tmp/out
ASK	sort --output=/tmp/x f
ASK	git diff --output=/tmp/x
ASK	eslint . --output-file r.txt
ASK	dotnet build --output out
ASK	npm test -- --outputFile=r.json
ASK	vitest run --outputFile=r.json
ASK	gh pr checks 12 --watch
ASK	tsc --noEmit --watch
ASK	python3 -m pytest --pdb
ASK	find -delete
ASK	git diff --ext-diff
ASK	git log --textconv -p
ASK	fd -x rm
ASK	fd pattern -X rm
ASK	fd pattern --exec rm
ASK	rg --pre ./evil x
ASK	rg x --hostname-bin ./evil
ASK	rg --pager less x
ASK	ag --pager less x
ASK	sort --compress-program=sh f
ASK	git grep -O x
ASK	git grep -n x --open-files-in-pager=vim
ASK	git fsck --lost-found
ASK	ps e
ASK	ps eaux
ASK	ps aux e
ASK	ps -E
ASK	ps -p 1 -E
ASK	ps -axE
ASK	ps -Eww -p 1
ASK	ps -p 1 -E -o command
ASK	ps -wwE -p 1
ASK	lsof +r 1 -i
ASK	npm test -- --watch
ASK	jest --watchAll
ASK	pytest --pdb
ASK	playwright test --ui
ASK	playwright --debug
ASK	vitest --ui
ASK	go build -o /tmp/bin
ASK	go test -c -o t.test
ASK	dotnet build -o out
ASK	cargo build --target-dir /tmp/t
ASK	eslint --fix .
ASK	eslint . -o report.txt
ASK	prettier --write .
ASK	ruff check --fix .
ASK	ruff check --output-file=/u/.zshrc .
ASK	ruff check -o /u/.zshrc .
ASK	rspec --out /u/.zshrc
ASK	rspec -o /u/.zshrc spec
ASK	ruff check --watch .
ASK	pyright --watch
ASK	jq -n env
ASK	jq -n '$ENV'
RUN	ruff check .
RUN	rspec spec/models
RUN	pyright src
RUN	jq -r .name package.json
ASK	find . '-delete'
ASK	find . "-delete"
ASK	find . \-delete
ASK	find .	-delete
ASK	find . -name x '-exec' rm {} ;
ASK	git diff '--output=/u/.zshrc'
ASK	git diff "--output=/u/.zshrc"
ASK	tail '-f' app.log
ASK	fd x "-x" rm
ASK	sort -o /u/.zshrc f
ASK	sort f -o /u/.zshrc
ASK	tree -o /u/.zshrc
ASK	uniq in.txt /u/.zshrc
ASK	uniq -c in.txt /u/.zshrc
ASK	pytest --basetemp=/u/proj
ASK	python3 -m pytest --basetemp /u/proj tests
RUN	tail -2 /x-int-fix/a
RUN	grep spend-ok notes.md
RUN	git diff | grep -- '-delete'
RUN	find . -name '*-delete*'
RUN	sort -u f
RUN	tree -L 2 src
RUN	uniq -c
RUN	uniq in.txt
RUN	pytest -x tests/
TABLE
echo "test_perm_ask_tokens: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
