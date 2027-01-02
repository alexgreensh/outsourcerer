"""Full paths and the shell, as this system's Python finds them."""
import os
import re
import shutil


def native(text, windows=os.name == "nt"):
    """Git Bash writes C:/repo as /c/repo, which Windows Python does not read as a full path."""
    return re.sub(r"^/([a-zA-Z])(?:/|$)", r"\1:/", text) if windows else text


def bash():
    """Windows looks in its own folder before PATH, where bash is the Linux one and may not run at all."""
    return os.name == "nt" and shutil.which("bash") or "bash"
