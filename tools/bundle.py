"""Builds the single-file Roomfill.ps1 from src/: splices the sidecar and keeper sources into the
template and fills in the version and plugin hash.

  python3 tools/bundle.py <version> <Roomfill.dll sha256>
"""
import hashlib
import pathlib
import sys

root = pathlib.Path(__file__).resolve().parent.parent
version, dll_sha = sys.argv[1], sys.argv[2].upper()
tpl = (root / "src" / "Roomfill.template.ps1").read_text(encoding="utf-8")
side = (root / "src" / "sidecar" / "roomfill_ai.py").read_text(encoding="utf-8")
keep = (root / "src" / "keeper" / "Keeper.cs").read_text(encoding="utf-8")
dash = (root / "src" / "dash" / "Dash.cs").read_text(encoding="utf-8")
qr = (root / "src" / "dash" / "Qr.cs").read_text(encoding="utf-8")
web = (root / "src" / "dash" / "Web.cs").read_text(encoding="utf-8")
spk = (root / "src" / "dash" / "SpeakerTest.cs").read_text(encoding="utf-8")
rpr = (root / "src" / "dash" / "RoomProbe.cs").read_text(encoding="utf-8")
dlg = (root / "src" / "dash" / "Dialogue.cs").read_text(encoding="utf-8")
dsk = (root / "src" / "desk" / "Desk.cs").read_text(encoding="utf-8")
abt = (root / "src" / "dash" / "AbTest.cs").read_text(encoding="utf-8")
mou = (root / "src" / "dash" / "Mouse.cs").read_text(encoding="utf-8")
for name, body in (("sidecar", side), ("keeper", keep), ("dash", dash), ("qr", qr), ("web", web), ("speakertest", spk), ("roomprobe", rpr), ("dialogue", dlg), ("abtest", abt), ("desk", dsk), ("mouse", mou)):
    if any(line.startswith("'@") for line in body.splitlines()):
        sys.exit(f"{name} contains a line starting with '@ (would end the here-string)")
out = (tpl.replace("@@SIDECAR@@", side.rstrip("\n"))
          .replace("@@KEEPER@@", keep.rstrip("\n"))
          .replace("@@DASH@@", dash.rstrip("\n"))
          .replace("@@QR@@", qr.rstrip("\n"))
          .replace("@@WEB@@", web.rstrip("\n"))
          .replace("@@SPEAKERTEST@@", spk.rstrip("\n"))
          .replace("@@ROOMPROBE@@", rpr.rstrip("\n"))
          .replace("@@DIALOGUE@@", dlg.rstrip("\n"))
          .replace("@@ABTEST@@", abt.rstrip("\n"))
          .replace("@@MOUSE@@", mou.rstrip("\n"))
          .replace("@@DESK@@", dsk.rstrip("\n"))
          .replace("@@VERSION@@", version)
          .replace("@@DLL_SHA@@", dll_sha))
assert not any(k in out for k in ("@@SIDECAR@@", "@@KEEPER@@", "@@DASH@@", "@@QR@@", "@@WEB@@", "@@SPEAKERTEST@@", "@@ROOMPROBE@@", "@@DIALOGUE@@", "@@ABTEST@@", "@@DESK@@", "@@MOUSE@@", "@@VERSION@@", "@@DLL_SHA@@")), "unfilled placeholder"
dst = root / "Roomfill.ps1"
# UTF-8 with BOM: Windows PowerShell 5.1 reads BOM-less files as ANSI
dst.write_bytes(b"\xef\xbb\xbf" + out.replace("\r\n", "\n").replace("\n", "\r\n").encode("utf-8"))
print(f"{dst} {dst.stat().st_size} bytes, sha256 {hashlib.sha256(dst.read_bytes()).hexdigest()}")
