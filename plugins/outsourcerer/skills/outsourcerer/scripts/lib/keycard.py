"""Reduce the actual child environment immediately before exec. Never serialize values."""
import json
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys

NAME = re.compile(r"[A-Za-z_][A-Za-z_0-9]*")
PART = re.compile(r"(?:^|[^A-Z0-9])(?:KEY|PASS|PASSWD|PAT|JWT|CREDS|CREDENTIALS?|COOKIES?|AUTHORIZATION"
                  r"|[A-Z0-9]*(?:APIKEY|TOKEN|SECRET|PASSWORD|PASSPHRASE))(?:$|[^A-Z0-9])"
                  r"|[^A-Z0-9]PWD$")  # MYSQL_PWD, never PWD or OLDPWD
BEARER = re.compile(r"^\s*(?:Bearer|Basic)\s+\S", re.I)
POINTERS = set("""
SSH_AUTH_SOCK SSH_AGENT_PID SSH_ASKPASS GIT_ASKPASS GIT_SSH_COMMAND GIT_CREDENTIAL_HELPER
AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE AWS_WEB_IDENTITY_TOKEN_FILE
AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_ACCESS_KEY_ID
GOOGLE_APPLICATION_CREDENTIALS CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE CLOUDSDK_CONFIG
AZURE_CONFIG_DIR KUBECONFIG DATABASE_URL REDIS_URL MONGODB_URI PGPASSFILE PGPASSWORD
DOCKER_CONFIG NPM_CONFIG_USERCONFIG NETRC GROKBOT_WEBHOOK_URL GH_CONFIG_DIR GITHUB_PAT GITLAB_PAT
BASH_ENV ENV WITH_SPEC
""".split())
INTERNAL = {"OSRC_JOB_DIR", "OSRC_JOB_TOKEN", "SESSION_CLAIM_TOKEN", "OSRC_SESSION_CLAIM_TOKEN",
            "OSRC_HEARTBEAT_TOKEN"}
LANES = {
    "codex": "OPENAI_API_KEY CODEX_API_KEY",
    "claude": "ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN",
    "bridge": "ANTHROPIC_AUTH_TOKEN",
    "or": "OPENROUTER_API_KEY",
    "or-claude": "OPENROUTER_API_KEY ANTHROPIC_AUTH_TOKEN",
    "local": "OSRC_LOCAL_KEY",
    "shim": "OSRC_SHIM_KEY",
    "devin": "DEVIN_API_KEY DEVIN_TOKEN",
    "droid": "FACTORY_API_KEY",
    "cursor": "CURSOR_API_KEY",
    "warp": "WARP_API_KEY",
    "cline": "CLINE_API_KEY",
    "hermes": "HERMES_API_KEY",
    "pi": "PI_API_KEY",
    "opencode": "OPENCODE_API_KEY OPENCODE_GO_API_KEY",
    "agy": "", "http": "", "check": "",
}
ALIASES = {"cc": "claude", "cx": "codex", "dv": "devin", "gm": "agy", "gemini": "agy",
           "cursor-agent": "cursor", "agent": "cursor", "oz": "warp"}
PROVIDERS = {
    "anthropic": "ANTHROPIC_API_KEY", "openai": "OPENAI_API_KEY", "openrouter": "OPENROUTER_API_KEY",
    "google": "GOOGLE_API_KEY GEMINI_API_KEY", "google-vertex": "GOOGLE_APPLICATION_CREDENTIALS",
    "xai": "XAI_API_KEY", "groq": "GROQ_API_KEY", "deepseek": "DEEPSEEK_API_KEY",
    "mistral": "MISTRAL_API_KEY", "tokenrouter": "TOKENROUTER_API_KEY",
    "opencode": "OPENCODE_API_KEY OPENCODE_ZEN_API_KEY",
    "opencode-go": "OPENCODE_API_KEY OPENCODE_GO_API_KEY",
}


def enabled(name):
    return os.getenv(name, "").lower() in ("1", "true", "yes", "on")


def login(lane, model):
    lane = ALIASES.get(lane, lane)
    keep = set(LANES[lane].split())
    if lane == "claude":
        if enabled("CLAUDE_CODE_USE_BEDROCK"):
            keep.update("AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SHARED_CREDENTIALS_FILE AWS_CONFIG_FILE "
                        "AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_BEARER_TOKEN_BEDROCK "
                        "AWS_WEB_IDENTITY_TOKEN_FILE".split())
        if enabled("CLAUDE_CODE_USE_VERTEX"):
            keep.add("GOOGLE_APPLICATION_CREDENTIALS")
        if enabled("CLAUDE_CODE_USE_FOUNDRY"):
            keep.update(("ANTHROPIC_FOUNDRY_API_KEY", "AZURE_CLIENT_SECRET", "AZURE_CONFIG_DIR"))
    if lane in ("opencode", "pi", "hermes", "cline", "droid", "warp"):
        provider, sep, _ = model.partition("/")
        if sep:
            if lane == "opencode":
                keep.clear()
            keep.update(PROVIDERS.get(provider, "").split())
    return keep


def names(items):
    if not isinstance(items, list) or any(not NAME.fullmatch(n) for n in items):
        raise ValueError
    return set(items)


def standing(path):
    if not path.is_absolute():
        return set()
    try:
        info = path.lstat()
    except FileNotFoundError:
        return set()
    # Never follow a checkout's link, even if the target has restrictive permissions.
    if not stat.S_ISREG(info.st_mode) or path.is_symlink() or path.parent.is_symlink():
        raise ValueError
    if os.name != "nt" and (info.st_uid != os.getuid() or info.st_mode & 0o077):
        raise ValueError
    cwd = Path.cwd()
    physical = path.resolve(strict=True)
    if cwd in physical.parents and cwd != Path.home().resolve():
        raise ValueError
    for parent in physical.parents:
        if (parent / ".git").exists():
            raise ValueError
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    with os.fdopen(os.open(path, flags), encoding="utf8") as f:
        if not os.path.samestat(info, os.fstat(f.fileno())):
            raise ValueError
        config = json.load(f)
    allowed = names(config.get("user", []))
    for repo, grant in config.get("repos", {}).items():
        root = Path(repo)
        if not root.is_absolute():
            raise ValueError
        if root.exists() and (cwd == root.resolve() or root.resolve() in cwd.parents):
            allowed.update(names(grant))
    return allowed


def filtered(lane, model, grant, config):
    off = grant == "unfiltered-environment=yes"
    allow = login(lane, model)
    if not off:
        allow.update(names(grant.split(",") if grant else []))
        allow.update(standing(config))
    # Same EREs as cloudgate.sh. Python's re uses \s for the POSIX space class.
    patterns = Path(__file__).with_name("secret-patterns").read_text(encoding="ascii").splitlines()
    report, value = (re.compile(p.replace("[:space:]", r"\s"), re.ASCII) for p in patterns)
    if not report.pattern or not value.pattern:
        raise ValueError
    result, hidden = {}, []
    for key, data in os.environ.items():
        upper = key.upper()
        if upper in INTERNAL:
            continue
        if not off and key not in allow and (
            PART.search(upper) or upper in POINTERS or report.search(upper)
            or value.search(data) or BEARER.search(data) or upper.startswith(("BASH_FUNC_", "GIT_CONFIG_VALUE_"))
        ):
            hidden.append(key if NAME.fullmatch(key) else "<nonstandard name>")
        else:
            result[key] = data
    notice = "OFF (--with unfiltered-environment=yes)" if off else (
        "withheld " + (",".join(sorted(hidden)) or "none") + " | grant --with env=NAME")
    print("[keycard] " + notice + " | unsandboxed workers can still read login files", file=sys.stderr, flush=True)
    return result


def main():
    lane, model, grant, config, *cmd = sys.argv[1:]
    env = filtered(lane, model, grant, Path(config))
    if cmd == ["--drop-names"]:
        # Shell-function delegates must run in the caller to preserve their side effects.
        dropped = names(list(set(os.environ) - env.keys()))
        print("ok", *sorted(dropped))
        return
    if hasattr(signal, "SIGPIPE"):
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    if os.name == "nt":
        # exec returns to the caller at once here, and only bash finds npm's shell shims.
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        from native_path import bash
        sys.exit(subprocess.call([bash(), "-c", 'exec "$@"', "_", *cmd], env=env))
    os.execvpe(cmd[0], cmd, env)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    try:
        main()
    except Exception:
        sys.exit("keycard: could not filter or start worker. Check the lane, secret patterns and private keycards.json.")
