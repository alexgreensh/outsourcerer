"""Full paths as this system's Python reads them."""
import os
import re


def native(text, windows=os.name == "nt"):
    """Git Bash writes C:/repo as /c/repo, which Windows Python does not read as a full path."""
    return re.sub(r"^/([a-zA-Z])(?:/|$)", r"\1:/", text) if windows else text
