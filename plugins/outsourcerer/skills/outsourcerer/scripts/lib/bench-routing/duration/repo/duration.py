import re

UNITS = {"h": 3600, "m": 60, "s": 1}


def parse(text):
    m = re.match(r"(\d+)([hms])", text)
    if not m:
        raise ValueError(text)
    return int(m.group(1)) * UNITS[m.group(2)]
