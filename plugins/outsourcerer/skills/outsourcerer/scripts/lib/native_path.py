"""Full paths and the shell, as this system's Python finds them."""
import os
import re


def native(text, windows=os.name == "nt"):
    """Git Bash writes C:/repo as /c/repo, which Windows Python does not read as a full path."""
    return re.sub(r"^/([a-zA-Z])(?:/|$)", r"\1:/", text) if windows else text


def bash(windows=os.name == "nt"):
    """Windows looks in its own folder before PATH, where bash is the Linux one and may not run at all.
    Not shutil.which: it also takes a bash.bat from the current folder, which may be someone else's repository."""
    if windows:
        for folder in os.environ.get("PATH", "").split(os.pathsep):
            folder = folder.strip('"')
            found = os.path.join(folder, "bash.exe")
            if os.path.isabs(folder) and os.path.isfile(found):
                return found
        raise FileNotFoundError("No bash.exe on PATH. Run Outsourcerer from Git Bash.")
    return "bash"
