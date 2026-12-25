"""Build the standalone Truffly site without the archived upstream pages."""
from pathlib import Path
from shutil import copyfile

root = Path(__file__).resolve().parent
out = root / "dist"
out.mkdir(exist_ok=True)
if any(path.name not in {"index.html", "pig.svg"} for path in out.iterdir()):
    raise SystemExit("Move the legacy dist folder aside before building Truffly.")
for name in ("index.html", "pig.svg"):
    copyfile(root / name, out / name)
