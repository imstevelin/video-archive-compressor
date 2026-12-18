"""Copy license texts for the locked dependencies of the distributed pairing library."""
import json
from pathlib import Path
import shutil
import subprocess
import sys

manifest = Path(__file__).with_name("Cargo.toml")
destination = Path(sys.argv[1])
metadata = json.loads(subprocess.check_output([
    "cargo", "metadata", "--locked", "--format-version", "1",
    "--manifest-path", str(manifest), "--filter-platform", sys.argv[2],
]))
destination.mkdir(parents=True, exist_ok=True)
notices = []
for package in sorted(metadata["packages"], key=lambda item: item["name"]):
    if package["source"] is None:
        continue
    title = package["name"] + "-" + package["version"]
    notices.append(f'{title}  {package["license"]}')
    source = Path(package["manifest_path"]).parent
    files = [path for path in source.iterdir()
             if path.is_file() and path.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "NOTICE"))]
    if not files:
        raise RuntimeError(f"License text unavailable for {title}")
    directory = destination / title
    directory.mkdir(exist_ok=True)
    for path in files:
        shutil.copyfile(path, directory / path.name)
(destination / "DEPENDENCIES.txt").write_text("\n".join(notices) + "\n", encoding="utf-8")
