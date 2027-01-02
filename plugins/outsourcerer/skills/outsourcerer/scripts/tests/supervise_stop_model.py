"""Exhaust docs/models/supervise_stop.tla with and without atomic retirement."""
import signal
from typing import NamedTuple


class State(NamedTuple):
    gen: int = 1
    outer: str = "boot"
    worker: bool = False
    forking: bool = False
    orphan: bool = False
    retry: str = "none"
    loop: bool = False
    seen: int = 0
    request: int = 0
    mark: int = 0
    sent: bool = False
    stray: bool = False
    result: str = "none"
    clean: bool = False


def steps(x, fixed, protected, revised):
    change = x._replace
    live = x.outer == "live"
    if x.outer == "boot":
        if not fixed and not x.loop:
            yield "early loop", change(loop=True)
        for loop in (False, True):
            yield "start", change(outer="live", worker=not protected, forking=protected,
                                  loop=loop or x.loop, mark=0)
    if x.forking:
        # TERM before fork withdraws the ticket and the child inherits ignored TERM.
        withdrawn = x.stray and not x.mark
        yield "fork", change(forking=False, worker=not (revised and withdrawn),
                             orphan=withdrawn and not revised)
    if protected and x.mark == x.gen and x.retry == "none":
        yield "retry", change(retry="named" if revised else "silent")
    if (x.worker or x.loop) and not x.seen:
        yield "observe", change(seen=x.gen)
    if x.seen and not x.request and (not fixed or (live and x.seen == x.gen and
                                                   not (protected and x.stray))):
        yield "publish", change(request=x.seen, mark=x.seen)
    if x.worker:
        yield "finish", change(worker=False)
    if live and not x.worker and not x.forking:
        stop = fixed and x.mark == x.gen
        yield "retire", change(outer="closing", loop=x.loop and not fixed,
                               result="stop" if stop else x.result, mark=0 if fixed else x.mark)
    if x.outer != "done":
        for external, enabled in [(True, (live or x.outer == "closing") and not x.stray),
                                  (False, not fixed and x.request and not x.sent)]:
            if not enabled:
                continue
            if protected and x.request == x.gen:
                result = x.result
            elif protected and x.outer == "closing":
                result = "fail"
            elif not live:
                result = "143" if x.outer == "closing" else "fail"
            elif not fixed and x.mark:
                result = "stop"
            else:
                result = "fail" if x.result == "none" else x.result
            yield ("stray" if external else "TERM"), change(
                stray=x.stray or external, sent=x.sent or not external, result=result,
                mark=0 if not fixed and live else x.mark)
    if x.outer == "closing":
        yield "leave", change(outer="done", loop=False,
                              clean=x.clean or (x.result == "stop" and x.request == x.gen))
    if x.outer == "done" and x.gen == 1:
        yield "reuse", change(gen=2, outer="boot", result="none", stray=False)


def explore(fixed, protected=False, revised=False):
    visited, path, failures = set(), set(), {}

    def visit(x, trace):
        # Fairness excludes infinite stuttering. Check that every other path
        # really ends, so CleanStop can be checked at every terminal state.
        assert x not in path
        if x in visited:
            return
        visited.add(x)
        path.add(x)
        if x.result == "stop" and x.request != x.gen:
            failures.setdefault("NoFalseStop", trace)
        if x.mark and (x.mark != x.gen or x.outer == "done"):
            failures.setdefault("NoStaleRequest", trace)
        if x.outer == "closing" and x.result == "143" and x.request == x.gen and x.stray:
            failures.setdefault("ClosingSignal", trace)
        if x.orphan:
            failures.setdefault("Orphan", trace)
        if x.retry == "silent":
            failures.setdefault("HiddenRetry", trace)
        edges = list(steps(x, fixed, protected, revised))
        if not edges:
            assert x.outer == "done" and x.gen == 2
            if x.request and not x.clean:
                failures.setdefault("CleanStop", trace)
        for name, successor in edges:
            visit(successor, trace + [name])
        path.remove(x)

    visit(State(), [])
    label = "fixed" if revised else "previous" if protected else "ticket" if fixed else "base"
    print(label, len(visited), "states,", len(failures), "violations")
    for name, trace in failures.items():
        print(name, " -> ".join(trace))
    return set(failures)


if __name__ == "__main__":
    signal.alarm(5)
    assert explore(False) == {"CleanStop", "NoFalseStop", "NoStaleRequest", "ClosingSignal"}
    assert explore(True) == {"CleanStop", "ClosingSignal"}
    assert explore(True, True) == {"Orphan", "HiddenRetry"}
    assert not explore(True, True, True)
