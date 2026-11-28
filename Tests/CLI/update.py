from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import sleep


binary = sys.argv[1]
with TemporaryDirectory(prefix="dscope-update-") as directory:
    base = Path(directory).resolve()
    root = base / "root"
    snapshot = base / "snapshot.dscope"
    output = base / "output.dscope"
    root.mkdir()
    payload = root / "payload"
    payload.write_bytes(b"a" * 4096)
    subprocess.run([binary, "scan", str(root), "--save", str(snapshot), "--json"],
                   check=True, stdout=subprocess.DEVNULL)
    original = snapshot.read_bytes()
    output.write_bytes(original)

    payload.unlink()
    sleep(1)
    for name, message in (("empty", "cannot verify size drop"), ("missing", "cannot check")):
        for destination in ([], ["--output", str(output)]):
            result = subprocess.run([binary, "update", str(snapshot), "--json", *destination],
                                    capture_output=True, text=True)
            assert result.returncode != 0 and message in result.stderr, (name, result)
            assert snapshot.read_bytes() == original
            assert output.read_bytes() == original
        if name == "empty":
            root.rmdir()
