"""Shared credential detection for diagnostic output and findings."""
import re
import sys

NAME = r'(?:api[-_]?key|token|secret|pass(?:w(?:or)?d)?|authorization)'
VALUE = r'''(?:(?:bearer|basic)[ \t]+)?(?:"(?:\\.|[^"\\])*(?:"|$)|'(?:\\.|[^'\\])*(?:'|$)|\S+)'''
TOKEN = re.compile(
    r'sk-[A-Za-z0-9._-]{8,}|xox[baprs]-[A-Za-z0-9-]{8,}|gh[pousr]_[A-Za-z0-9]{8,}'
    r'|AKIA[0-9A-Z]{16}|github_pat_[0-9A-Za-z_]{20,}|AIza[0-9A-Za-z_-]{35}'
)
SECRET = re.compile(
    rf'''(?i:(?:--?[\w-]*{NAME}(?:[ \t]*[:=][ \t]*|[ \t]+)|["']?{NAME}["']?[ \t]*[:=][ \t]*|\bbearer[ \t]+){VALUE})'''
    r'|\b[a-zA-Z][a-zA-Z0-9+.-]*://[^/:@\s]+:[^/@\s]+@\S*'
    + "|" + TOKEN.pattern
)

if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    for raw in sys.stdin.buffer:   # a broken byte is dropped, so it cannot split a secret in two
        print(SECRET.sub("[REDACTED]", raw.decode("utf-8", "ignore").rstrip("\r\n")))
