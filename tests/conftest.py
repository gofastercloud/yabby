"""Pytest fixtures shared by the OpenDeclawed unit test suite.

The wizard ships as a runnable script (`scripts/wizard.py`), not an
installable package. We add `scripts/` to `sys.path` once here so tests
can `import wizard` directly without a sys.path dance in every file.
"""

from __future__ import annotations

import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"

# Prepend so a `scripts/wizard.py` import beats any installed package.
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))
