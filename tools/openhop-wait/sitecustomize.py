# oc-openhop-wait-patch
"""Wrap openhop's zen_proxy at import time, from outside openhop's own directories.

openhop re-copies its worker scripts out of the PyInstaller bundle on every deploy
(openhop_app._deploy_scripts_and_shims), so a patched scripts/zen_proxy.py is overwritten by the
next start or repair. This lives in the user's site-packages instead: it installs one meta_path
finder that only handles the name "zen_proxy" and wraps the module after its own code has run.

Anything unexpected disables the wrapper and leaves every other import untouched.
"""

from __future__ import annotations

import importlib
import importlib.machinery
import sys

_TARGET = "zen_proxy"
_IMPL = "zen_proxy_wait"


class _Loader:
    """Delegating loader that patches the module once its real code has executed."""

    def __init__(self, inner, impl):
        self._inner = inner
        self._impl = impl

    def create_module(self, spec):
        return self._inner.create_module(spec)

    def exec_module(self, module):
        self._inner.exec_module(module)
        if module.__name__ == _TARGET:
            try:
                self._impl.patch_module(module)
            except Exception:
                pass


class _Finder:
    """Only claims "zen_proxy"; everything else falls through to the normal finders."""

    def __init__(self, impl):
        self._impl = impl

    def find_spec(self, name, path=None, target=None):
        if name != _TARGET:
            return None
        spec = importlib.machinery.PathFinder.find_spec(name, path)
        if spec is None or spec.loader is None:
            return None
        if not hasattr(spec.loader, "exec_module"):
            return None
        spec.loader = _Loader(spec.loader, self._impl)
        return spec


def _install() -> bool:
    try:
        impl = importlib.import_module(_IMPL)
    except Exception:
        return False
    if not hasattr(impl, "patch_module"):
        return False
    sys.meta_path.insert(0, _Finder(impl))
    return True


try:
    if not sys.flags.no_site:
        _install()
except Exception:
    pass
