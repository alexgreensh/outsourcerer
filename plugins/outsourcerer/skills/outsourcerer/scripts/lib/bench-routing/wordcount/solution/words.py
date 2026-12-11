import re
from collections import Counter


def top_words(text, n):
    words = re.findall(r"[a-z0-9]+(?:'[a-z0-9]+)*", text.lower())
    counts = Counter(words)
    return sorted(counts.items(), key=lambda kv: (-kv[1], kv[0]))[:n]
