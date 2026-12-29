"""Conservative wording variants for display-only decision hints."""
import re


ALIASES = {"colour": "color", "retain": "keep"}
ATTRIBUTES = {"color", "format", "font", "language", "size", "style", "width"}


def hint_key(text):
    # Keep direction, negation, quantities and qualifiers. A bag of words
    # cannot distinguish copying A to B from copying B to A.
    text = " ".join(text.casefold().split()).rstrip("? ")
    text = re.sub(r"^(?:what|which) (?:is )?(?:the )?", "", text)
    text = re.sub(r"^(?:preferred |preference for )| (?:preference|do (?:we|you) prefer)$", "", text)
    text = text.replace(" should we use for ", " for ")
    terms = [ALIASES.get(w, w) for w in re.findall(r"\w+|[^\w\s]", text) if w != "the"]
    # Only transpose known attributes, never an arbitrary action and its object.
    if len(terms) >= 3 and terms[0] in ATTRIBUTES and terms[1] in ("for", "of"):
        terms = terms[2:] + terms[:1]
    if sum(word.isalnum() and word not in {"a", "an", "for", "of", "to", "we", "do", "should"}
           for word in terms) < 2:
        return None
    return tuple(terms)
