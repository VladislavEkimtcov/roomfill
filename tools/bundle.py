"""Builds the single-file Roomfill.ps1 from src/: splices the sidecar, keeper and window sources into the
template and fills in the version and plugin hash.

  python3 tools/bundle.py <version> <Roomfill.dll sha256>
"""
import hashlib
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parent.parent
version, dll_sha = sys.argv[1], sys.argv[2].upper()
out = (root / "src" / "Roomfill.template.ps1").read_text(encoding="utf-8")
parts = {"SIDECAR": "sidecar/roomfill_ai.py", "KEEPER": "keeper/Keeper.cs", "DESK": "desk/Desk.cs", "MANIFEST": "dash/app.manifest"}
# the window: every file of src/dash has its placeholder, @@APP@@ for App.cs and so on
sources = sorted((root / "src" / "dash").glob("*.cs"))
parts.update({p.stem.upper(): f"dash/{p.name}" for p in sources})
for key, path in parts.items():
    body = (root / "src" / path).read_text(encoding="utf-8")
    if any(line.startswith("'@") for line in body.splitlines()):
        sys.exit(f"{path} contains a line starting with '@ (would end the here-string)")
    if out.count(f"@@{key}@@") != 1:
        sys.exit(f"the template needs @@{key}@@ once, for {path}")
    out = out.replace(f"@@{key}@@", body.rstrip("\n"))
out = out.replace("@@VERSION@@", version).replace("@@DLL_SHA@@", dll_sha)
left = re.search(r"@@[A-Z_]+@@", out)
if left:
    sys.exit(f"unfilled placeholder {left.group()}")
dst = root / "Roomfill.ps1"
# UTF-8 with BOM: Windows PowerShell 5.1 reads BOM-less files as ANSI
dst.write_bytes(b"\xef\xbb\xbf" + out.replace("\r\n", "\n").replace("\n", "\r\n").encode("utf-8"))
print(f"{dst} {dst.stat().st_size} bytes, sha256 {hashlib.sha256(dst.read_bytes()).hexdigest()}")
