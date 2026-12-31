"""Check optional item assignments before the factory parses or creates any tasks."""
import csv
import json
import sys
from collections import defaultdict
from pathlib import Path


def names(text):
    values = [item.strip() for item in next(csv.reader([text.strip()], skipinitialspace=True, strict=True), [])]
    if not values or not all(values):
        raise ValueError("empty item name")
    return list(dict.fromkeys(values))


def check(lines, directory):
    items = None
    covers = {}
    owners = defaultdict(list)
    output = []
    for n, line in enumerate(lines, 1):
        text = line.strip()
        if not text or text.startswith("#"):
            output.append(line)
            continue
        if text.startswith("items:"):
            if items is not None or covers:
                raise ValueError("put one items: header before the tasks")
            value = text[6:].strip()
            if value.startswith("@"):
                path = directory / value[1:].strip()
                if not path.is_file():
                    raise ValueError(f"no such items file: {path}")
                values = []
                with path.open(encoding="utf8") as stream:
                    for row in stream:
                        if row.strip() and not row.lstrip().startswith("#"):
                            values.extend(names(row))
                items = list(dict.fromkeys(values))
                if not items:
                    raise ValueError(f"no items in {path}")
            else:
                items = names(value)
            output.append("\n")
            continue
        fields = line.rstrip("\r\n").split("|")
        key = fields[0].strip()
        kept = fields[:2]
        assigned = None
        for field in fields[2:]:
            option, sep, value = field.partition("=")
            if items is None or not sep or option.strip() != "covers":
                kept.append(field)
            elif assigned is not None:
                raise ValueError(f"line {n}: repeated covers for {key}")
            else:
                assigned = names(value)
        covers[key] = assigned or []
        for item in covers[key]:
            owners[item].append(key)
        output.append("|".join(kept) + "\n")
    if items is None:
        return {}, output
    declared = set(items)
    missing = [item for item in items if item not in owners]
    unknown = [f"{item} ({', '.join(keys)})" for item, keys in owners.items() if item not in declared]
    doubled = [f"{item} ({', '.join(keys)})" for item, keys in owners.items() if len(keys) > 1]
    if doubled:
        print("Covered more than once: " + ", ".join(doubled), file=sys.stderr)
    problems = []
    if missing:
        problems.append("uncovered: " + ", ".join(missing))
    if unknown:
        problems.append("unknown items: " + ", ".join(unknown))
    if problems:
        raise ValueError(". ".join(problems))
    return dict(items=items, covers=covers), output


if __name__ == "__main__":
    try:
        sys.stdin.reconfigure(encoding="utf-8")
        sys.stdout.reconfigure(encoding="utf-8", newline="\n")
        metadata, rows = check(sys.stdin, Path(sys.argv[1]).parent)
        print(json.dumps(metadata))
        sys.stdout.writelines(rows)
    except (ValueError, OSError, csv.Error) as error:
        sys.exit(f"plan start: {error}")
