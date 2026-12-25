"""Runs the base compliance suite, or with --mcp the checks of the optional spec/MCP.md."""

from pathlib import Path
import sys
import unittest


def main() -> int:
    pattern = "test_mcp.py" if "--mcp" in sys.argv[1:] else "test_compliance.py"
    tests_dir = Path(__file__).resolve().parent / "tests"
    suite = unittest.defaultTestLoader.discover(start_dir=str(tests_dir), pattern=pattern)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
