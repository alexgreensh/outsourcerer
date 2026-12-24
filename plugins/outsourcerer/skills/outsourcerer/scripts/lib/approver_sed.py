"""Reads a sed script for approver_classify.py: raises Hold unless every command in it only edits text."""
from __future__ import annotations

from approver_guards import Hold


def sed_address_end(script: str, i: int) -> int:
    """Index just past the / that closes the regex address opened at i. An escaped / does not close it."""
    i += 1
    while i < len(script) and script[i] != "/":
        i += 2 if script[i] == "\\" else 1
    if i >= len(script):
        raise Hold("sed address not closed")
    return i + 1


def sed_script_ok(script: str) -> None:
    """Only an address plus p, d, q, =, n, N, and s/// with flags g|p|I|digits. Anything else
    (w, W, e, r, R, a, i, c, s///w, s///e, labels, braces) holds. So does any [ : inside a bracket
    expression the delimiter is literal, so where a command ends depends on the sed version."""
    if "[" in script:
        raise Hold("sed script with a bracket expression")
    i, n = 0, len(script)
    while i < n:
        while i < n and script[i] in " ;\t":
            i += 1
        if i >= n:
            break
        while i < n and (script[i].isdigit() or script[i] in "$,!"):
            i += 1
        if i < n and script[i] == "/":
            i = sed_address_end(script, i)
            if i < n and script[i] == ",":
                i += 1
                while i < n and (script[i].isdigit() or script[i] == "$"):
                    i += 1
                if i < n and script[i] == "/":
                    i = sed_address_end(script, i)
            while i < n and script[i] == " ":
                i += 1
        if i >= n:
            raise Hold("sed address without a command")
        c = script[i]
        if c in "pdq=nN":
            i += 1; continue
        if c == "s" and i + 1 < n:
            d = script[i + 1]
            if d.isalnum() or d in " \\":
                raise Hold("sed s with an unusual delimiter")
            parts, j = 0, i + 2
            while j < n and parts < 2:
                if script[j] == "\\":
                    j += 2; continue
                if script[j] == d:
                    parts += 1
                j += 1
            if parts < 2:
                raise Hold("sed s not closed")
            while j < n and script[j] != ";":
                if script[j] not in "gpI0123456789 ":
                    raise Hold("sed s flag writes or executes: " + script[j])
                j += 1
            i = j; continue
        raise Hold("sed command not on the allowlist: " + c)
