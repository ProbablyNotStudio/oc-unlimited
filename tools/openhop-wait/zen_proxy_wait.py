# oc-openhop-wait-patch
"""Bounded retry for openhop's App-Only WARP listener (127.0.0.1:40000).

openhop's zen_proxy refuses OpenCode traffic the moment its local WARP SOCKS5 listener does not
answer (NoRealIpError). That listener is unbound for a beat whenever WARP rebinds it around a hop,
so requests that land in that beat are dropped even though the tunnel is seconds away from working.

This module wraps zen_proxy._open_warp_direct and turns that refusal into a bounded wait. The
fail-closed contract is unchanged: if the listener is still dead when the budget runs out, the
original NoRealIpError propagates and no traffic leaves on the host IP. A refusal that reports a
real leak (tunnel up, wrong egress IP) is never retried, because waiting cannot fix it.
"""

from __future__ import annotations

import os
import time

MARKER = "_oc_wait_patched"
LEAK_MARKER = "leaking the real IP"
ENV_BUDGET = "OUC_WARP_PROXY_WAIT_SEC"
DEFAULT_BUDGET_SEC = 20.0
MIN_BUDGET_SEC = 2.0
MAX_BUDGET_SEC = 60.0
FIRST_DELAY_SEC = 0.25
MAX_DELAY_SEC = 1.0


def budget_sec() -> float:
    """Total time to keep retrying a dead listener, clamped to a sane window."""
    try:
        raw = float(os.environ.get(ENV_BUDGET, "") or DEFAULT_BUDGET_SEC)
    except ValueError:
        raw = DEFAULT_BUDGET_SEC
    return min(max(raw, MIN_BUDGET_SEC), MAX_BUDGET_SEC)


def wrap_open_warp_direct(fn, refusal_error, budget=None, sleep=time.sleep, clock=time.monotonic):
    """Return fn with a bounded retry around refusals that a rebinding listener can recover from."""
    if getattr(fn, MARKER, False):
        return fn

    def wrapped(*args, **kwargs):
        limit = budget_sec() if budget is None else float(budget)
        deadline = clock() + limit
        delay = FIRST_DELAY_SEC
        while True:
            try:
                return fn(*args, **kwargs)
            except refusal_error as exc:
                # A real leak means the tunnel is up and the exit IP is wrong: retrying only leaks longer.
                if LEAK_MARKER in str(exc):
                    raise
                if clock() >= deadline:
                    raise
                sleep(delay)
                delay = min(delay * 2.0, MAX_DELAY_SEC)

    wrapped.__wrapped__ = fn
    wrapped.__doc__ = getattr(fn, "__doc__", None)
    wrapped.__name__ = getattr(fn, "__name__", "wrapped")
    wrapped.__module__ = getattr(fn, "__module__", __name__)
    setattr(wrapped, MARKER, True)
    return wrapped


def patch_module(module) -> bool:
    """Wrap module._open_warp_direct in place. Returns True when the module was changed."""
    fn = getattr(module, "_open_warp_direct", None)
    refusal = getattr(module, "NoRealIpError", None)
    if fn is None or refusal is None or not callable(fn):
        return False
    module._open_warp_direct = wrap_open_warp_direct(fn, refusal)
    return True
