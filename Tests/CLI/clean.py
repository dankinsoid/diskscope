import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory


with TemporaryDirectory(prefix="dscope-clean-") as directory:
    root = Path(directory).resolve()
    for name in ("a/build", "a/apple-building-x", "flow-build"):
        (root / name).mkdir(parents=True)
    (root / "build").touch()

    for pattern, flag in (("build", "--glob"), ("^build$", "--regex")):
        for query in ([pattern], ["--name", pattern]):
            args = [sys.argv[1], "clean", *query, str(root), flag, "--dirs-only", "--json"]
            report = json.loads(subprocess.check_output(args))
            assert report["applied"] is False, report
            assert [match["path"] for match in report["matches"]] == [str(root / "a/build")], (
                args, report
            )
