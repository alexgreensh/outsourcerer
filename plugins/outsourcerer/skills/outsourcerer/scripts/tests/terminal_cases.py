"""Real tmux and screen sessions on private sockets: who may approve."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

LIB = Path(__file__).resolve().parents[1] / "lib"
CHECK = """import sys
sys.path.insert(0, sys.argv[1])
import rules
from pathlib import Path
rules.HOME = Path(sys.argv[2])
try:
    rules.require_person(None)
    word = "person"
except ValueError as exc:
    word = "refused " + str(exc)
except Exception as exc:
    word = "crashed " + repr(exc)
open(sys.argv[3], "w", encoding="utf-8").write(word)
"""


@unittest.skipIf(os.name == "nt" or not shutil.which("tmux"), "needs tmux")
class Terminal(unittest.TestCase):
    def setUp(self):
        # Unix socket paths are short, so the socket cannot live in a deep test home.
        folder = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name)
        self.socket = str(self.home / "s")
        self.env = {k: v for k, v in os.environ.items()
                    if k in ("PATH", "LANG", "LC_ALL", "TMPDIR")}
        self.env.update(HOME=str(self.home), OSRC_HOME=str(self.home), TERM="xterm", SHELL="/bin/sh", HISTFILE="/dev/null")
        (self.home / "check.py").write_text(CHECK, encoding="utf-8")
        self.addCleanup(self.tmux, "kill-server", check=False)

    def tmux(self, *args, check=True):
        return subprocess.run(["tmux", "-S", self.socket, "-f", "/dev/null", *args], env=self.env, check=check,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, encoding="utf-8").stdout

    def attach(self, session):
        self.viewer(["tmux", "-S", self.socket, "attach", "-t", session], self.env)
        self.until(lambda: self.tmux("list-clients", "-t", session))
        return int(self.tmux("list-clients", "-t", session, "-F", "#{client_pid}"))

    def viewer(self, command, env):
        import fcntl
        import termios
        # Orphan the viewer, so the terminal that runs this test is not one of its ancestors.
        screen, tty = os.openpty()
        pid = os.fork()
        if not pid:
            try:
                if os.fork():
                    os._exit(0)
                os.setsid()
                fcntl.ioctl(tty, termios.TIOCSCTTY, 0)
                for fd in range(3):
                    os.dup2(tty, fd)
                os.execvpe(command[0], command, env)
            finally:
                os._exit(1)
        os.waitpid(pid, 0)
        os.close(tty)
        self.addCleanup(os.close, screen)

    def until(self, ready):
        end = time.monotonic() + 40
        while time.monotonic() < end:
            if ready():
                return
            time.sleep(.1)
        self.fail("timed out")

    def ask(self, session, prefix=""):
        out = self.home / "out"
        out.unlink(missing_ok=True)
        self.tmux("send-keys", "-t", session, "%s%s -I %s %s %s %s" % (
            prefix, sys.executable, self.home / "check.py", LIB, self.home, out), "Enter")
        self.until(lambda: out.exists() and out.read_text(encoding="utf-8"))
        return out.read_text(encoding="utf-8")

    def test_detached_then_attached(self):
        self.tmux("new-session", "-d", "-s", "x", "/bin/sh")
        self.assertIn("attached", self.ask("x"))
        self.assertIn("attached", self.ask("x", "env -u TMUX "))
        self.tmux("new-session", "-d", "-s", "y", "/bin/sh")
        client = self.attach("y")
        self.assertIn("attached", self.ask("x"))
        self.assertEqual(self.ask("y"), "person")
        # The session's only viewer belongs to a running job.
        job = self.home / "jobs/a"
        job.mkdir(parents=True)
        (job / "pid").write_text(str(client), encoding="utf-8")
        (job / "status").write_text("running", encoding="utf-8")
        self.assertIn("refused", self.ask("y"))

    def test_detached_viewer(self):
        # A detached session that attaches to another one is still nobody watching.
        self.tmux("new-session", "-d", "-s", "x", "/bin/sh")
        self.tmux("new-session", "-d", "-s", "viewer", "env -u TMUX tmux -S %s attach -t x" % self.socket)
        self.until(lambda: self.tmux("list-clients", "-t", "x"))
        self.assertIn("attached", self.ask("x"))

    @unittest.skipUnless(shutil.which("screen"), "needs screen")
    def test_screen(self):
        # screen cannot name its viewers, so a job could attach its own.
        folder = self.home / "screens"
        folder.mkdir(mode=0o700)
        env = dict(self.env, SCREENDIR=str(folder))
        def sessions():
            return subprocess.run(["screen", "-ls"], env=env, stdout=subprocess.PIPE, encoding="utf-8").stdout

        for attached in (False, True):
            with self.subTest(attached=attached):
                out, go = (self.home / (word + str(attached)) for word in ("out", "go"))
                name = "x" + str(attached)
                self.addCleanup(subprocess.run, ["screen", "-S", name, "-X", "quit"], env=env,
                                stdout=subprocess.DEVNULL)
                subprocess.run(["screen", "-dmS", name, "sh", "-c",
                                'while [ ! -e "$1" ]; do sleep .1; done; shift; exec "$@"', "x", str(go),
                                sys.executable, "-I", str(self.home / "check.py"), str(LIB), str(self.home),
                                str(out)], env=env, check=True)
                self.until(lambda: name in sessions())
                if attached:
                    self.viewer(["screen", "-x", name], env)
                    self.until(lambda: "(Attached)" in sessions())
                go.touch()
                self.until(lambda: out.exists() and out.read_text(encoding="utf-8"))
                self.assertIn("refused screen cannot show", out.read_text(encoding="utf-8"))


class OldPids(unittest.TestCase):
    def test_reused_pid(self):
        """A finished job's old number must not make a person look like that job."""
        with tempfile.TemporaryDirectory() as folder:
            job = Path(folder) / "jobs/a"
            job.mkdir(parents=True)
            start = subprocess.check_output(["ps", "-o", "lstart=", "-p", str(os.getpid())], encoding="utf-8",
                                            env=dict(os.environ, LC_ALL="C", TZ="UTC0"))
            def owner():
                script = ('have() { false; }; OSRC_JOBS="$2"; caller="$3"; . "$1/lanemsg.sh"; '
                          '_osrc_lane_ancestors() { echo "$caller"; }; _ol_self_from_ancestors && echo "$_OL_SELF"')
                return subprocess.run(["bash", "-c", script, "x", str(LIB), str(job.parent), str(os.getpid())],
                                      stdout=subprocess.PIPE, encoding="utf-8").stdout.strip()
            for name in ("pid", "supervisor_pid"):
                (job / name).write_text(str(os.getpid()), encoding="utf-8")
                saved = job / (name + "_start.utc")
                for status, stamp, expected in [
                        ("running", "", "a"), ("", "", "a"), ("done", "", ""), ("failed", "", ""),
                        ("wedged", "", ""), ("permission-blocked", "", ""), ("done?", "", ""),
                        ("running", "Fri Jan 1 00:00:00 2021\n", ""), ("done", " ".join(start.split()) + "\n", "a")]:
                    with self.subTest(name=name, status=status, stamp=stamp):
                        (job / "status").write_text(status, encoding="utf-8")
                        saved.write_text(stamp, encoding="utf-8")
                        self.assertEqual(owner(), expected)
                saved.unlink()
                (job / name).unlink()


if __name__ == "__main__":
    unittest.main()
