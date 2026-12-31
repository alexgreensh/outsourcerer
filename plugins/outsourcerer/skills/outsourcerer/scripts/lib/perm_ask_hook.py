"""Ask about risky short options hidden behind another option in a Bash word."""
import json
import os
import re
import shlex
import sys


# Risky letters, short options with arguments, long options with arguments.
# Go and dotnet parse whole option names. Neither bundles short flags.
OPTIONS = {
    "sort": ("o", "kStT", "key buffer-size field-separator temporary-directory "
             "parallel sort random-source compress-program files0-from output"),
    "fd": ("xX", "dEteSocjC", "max-depth min-depth exact-depth exclude type extension "
           "size owner color threads base-directory ignore-file path-separator "
           "search-path changed-within changed-before max-results format"),
    "git grep": ("O", "ABCefm", "context before-context after-context max-count threads max-depth"),
    "tail": ("fF", "bcns", "blocks bytes lines sleep-interval pid max-unchanged-stats"),
    "tree": ("o", "PIHTL", "charset filelimit timefmt sort"),
    "ruff": ("o", "", "config color output-file output-format select ignore exclude cache-dir "
             "extension target-version stdin-filename per-file-ignores fixable unfixable"),
    "rspec": ("o", "IrOfpPeEt", "require options format out pattern example example-matches tag "
              "order seed exclude-pattern default-path deprecation-out"),
    "eslint": ("o", "cf", "config format output-file rule parser plugin global ext ignore-pattern "
               "stdin-filename cache-location max-warnings"),
    "pyright": ("w", "ptv", "project typeshedpath venvpath pythonpath pythonversion pythonplatform "
                "typeshed-path venv-path level verifytypes createstub"),
}
PREFIXES = {
    "command": ("", ""),
    "nohup": ("", ""),
    "env": ("uCSaP", "unset chdir split-string argv0"),
    "time": ("fo", "format output"),
    "xargs": ("aEdIJLnPRsS", "arg-file eof delimiter replace max-lines max-args max-procs max-chars"),
    "git": ("Cc", "git-dir work-tree namespace super-prefix config-env exec-path"),
}


def target(words):
    args = iter(words)
    word = next(args, None)
    while word is not None:
        if re.match(r"[a-zA-Z_][a-zA-Z_0-9]*=", word) or word == "!":
            word = next(args, None)
            continue
        name = os.path.basename(word)
        if name not in PREFIXES:
            return name, args
        short, long = PREFIXES[name]
        for word in args:
            if word == "--":
                break
            if not word.startswith("-") or word == "-":
                if name == "env" and word == "-":
                    continue
                break
            if name == "command" and word in ("-v", "-V"):
                return None, ()
            if word.startswith("--"):
                if word[2:] in long.split():
                    next(args, None)
            elif word[-1] in short and not any(c in short for c in word[1:-1]):
                next(args, None)
        else:
            return None, ()
        if word == "--":
            word = next(args, "")
        if name == "git":
            return "git " + word, args
    return None, ()


def fused(words):
    name, args = target(words)
    if name not in OPTIONS:
        return
    risks, values, long = OPTIONS[name]
    for word in args:
        if word == "--":
            break
        if word.startswith("--"):
            if word[2:] in long.split():
                next(args, None)
            continue
        if not word.startswith("-"):
            if name == "git grep":
                break
            continue
        for i, c in enumerate(word[1:], 1):
            if c in risks:
                if i > 1:
                    return f"{name} -{c} in a short option cluster"
                # Leading risky flags already have their own permission rules.
                if c == "o" and len(word) == 2:
                    next(args, None)
                break
            if c in values:
                if name == "tree":
                    if c != "L" or not word[i+1:i+2].isdigit():
                        next(args, None)
                    continue
                if name == "pyright" and i < len(word) - 1:
                    continue  # All letters are split into aliases before parsing.
                if i == len(word) - 1 and not (name == "rspec" and c == "p"):
                    next(args, None)
                break


# Mark only unquoted separators. shlex alone returns the same token for ";" and ;.
SHELL = re.compile(r"""'[^']*'|"(?:\\.|[^"\\])*"|\\.|(?<!\S)#[^\n]*|[<>]&[-0-9]+|([;&|\n()]+)""", re.S)
SUBSTITUTION = re.compile(r"""\\.|'[^']*'|(?<!\S)#[^\n]*|\$\(([^)]*)\)?|`([^`]*)`?""")


def mark(match):
    if match[1]:
        return "\0"
    if match[0].startswith("#") or match[0] == "\\\n":
        return ""
    return match[0]


def commands(text):
    lexer = shlex.shlex(SHELL.sub(mark, text), posix=True, punctuation_chars="\0")
    lexer.whitespace_split = True
    lexer.commenters = ""
    words = []
    for word in lexer:
        if word and not word.strip("\0"):
            yield words
            words = []
        else:
            words.append(word)
    yield words


CAT_DOCUMENT = re.compile(
    r"""[ \t]*(?:/[\w./-]+/)?cat[ \t]*(?:>>?[ \t]*[\w./-]+[ \t]*)?"""
    r"""<<(-?)[ \t]*(?:'([^'\n]+)'|"([^"\\\n]+)"|\\(\w+))"""
    r"""[ \t]*(?:>>?[ \t]*[\w./-]+[ \t]*)?(?:#[^\n]*)?\n"""
)


def literal_documents(text):
    # Only discard complete quoted input to cat. Shell input, pipelines and
    # expanding documents still need inspection, including substitutions.
    if "<<" not in text:
        return text
    parts = []
    pos = 0
    while pos < len(text):
        header = CAT_DOCUMENT.match(text, pos)
        if header:
            tabs, single, double, escaped = header.groups()
            delimiter = re.escape(single or double or escaped)
            end = re.compile(r"^" + (r"\t*" if tabs else "") + delimiter + r"$", re.M).search(text, header.end())
            if end:
                parts.append("cat\n")
                pos = end.end() + 1
                continue
        # Skip whole quoted words, even across lines. A line inside an argument
        # cannot introduce a document. Leave ambiguous redirections intact.
        for token in SHELL.finditer(text, pos):
            if token[1] and token[0].endswith("\n"):
                if "<<" in text[pos:token.start()]:
                    return "".join(parts) + text[pos:]
                parts.append(text[pos:token.end()])
                pos = token.end()
                break
        else:
            parts.append(text[pos:])
            break
    return "".join(parts)


def check(text):
    text = literal_documents(text)
    # A substitution contributes a word to the outer command. Inspect its body
    # separately, including when double quotes hide it from the outer lexer.
    bodies = []

    def substitute(match):
        if not match.lastindex:
            return match[0]
        bodies.append(match[match.lastindex])
        return "_"

    outer = SUBSTITUTION.sub(substitute, text)
    for body in bodies:
        reason = uncertain(body, substitution=True)
        if reason:
            return reason
    try:
        for words in commands(outer):
            reason = fused(words)
            if reason:
                return reason
    except ValueError:
        return uncertain(text)


def uncertain(text, substitution=False):
    # Keep quoted arguments intact whenever possible. Only fall back to raw
    # words if the lexer cannot close a quote or the substitution is nested.
    groups = None
    if substitution and "$(" not in text and "`" not in text:
        try:
            groups = list(commands(text))
        except ValueError:
            pass
    if groups is None:
        groups = (re.sub(r"""['"\\]""", "", part).split()
                  for part in re.split(r"[;&|\n()`]", text))
    for words in groups:
        if not any(len(w) > 2 and w.startswith("-") and not w.startswith("--") for w in words):
            continue
        for i, word in enumerate(words):
            name = os.path.basename(word)
            if name in OPTIONS or name == "git":
                reason = fused(words[i:])
                if reason:
                    return reason


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    event = json.load(sys.stdin.buffer)
    if event.get("tool_name", "Bash") == "Bash":
        reason = check(event.get("tool_input", {}).get("command", ""))
        if reason:
            print(json.dumps({"hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "ask",
                "permissionDecisionReason": reason,
            }}))
