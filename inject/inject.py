#!/usr/bin/env python3
"""
Inject CodaCustomOrder.dylib into an existing Coda .ipa (preserving CodaTweak.dylib
and PlugIns/CodaWidget.appex).

Usage:
    pip install lief
    python3 inject/inject.py <input.ipa> <CodaCustomOrder.dylib> <output.ipa>
"""

import os
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

try:
    import lief
except ImportError:
    print("Missing dependency: lief. Install with: pip install lief", file=sys.stderr)
    sys.exit(1)

LOAD_PATH = "@executable_path/Frameworks/CodaCustomOrder.dylib"


def inject_ipa(input_ipa: str, dylib_path: str, output_ipa: str) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        print(f"[1/4] Extracting {input_ipa} ...")
        with zipfile.ZipFile(input_ipa, "r") as zf:
            zf.extractall(tmp_dir)

        app_dir = tmp_dir / "Payload" / "Coda.app"
        exec_path = app_dir / "CodaIOS"
        if not exec_path.exists():
            raise FileNotFoundError(f"Could not find {exec_path}")

        fw_dir = app_dir / "Frameworks"
        fw_dir.mkdir(parents=True, exist_ok=True)
        dst_dylib = fw_dir / "CodaCustomOrder.dylib"
        print(f"[2/4] Copying dylib to {dst_dylib.relative_to(tmp_dir)} ...")
        shutil.copy2(dylib_path, dst_dylib)

        print(f"[3/4] Adding LC_LOAD_DYLIB ({LOAD_PATH}) to CodaIOS ...")
        fat = lief.MachO.parse(str(exec_path))
        if fat is None or len(fat) == 0:
            raise RuntimeError("Failed to parse CodaIOS Mach-O binary")

        binary = fat.at(0)
        existing = [lib.name for lib in binary.libraries]
        if LOAD_PATH not in existing:
            binary.add_library(LOAD_PATH)
            binary.write(str(exec_path))
        else:
            print("       Already injected, skipping duplicate LC_LOAD_DYLIB.")

        os.chmod(exec_path, 0o755)

        print(f"[4/4] Repacking -> {output_ipa} ...")
        out_path = Path(output_ipa)
        if out_path.exists():
            out_path.unlink()

        with zipfile.ZipFile(out_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for root, _, files in os.walk(tmp_dir):
                for name in files:
                    full = Path(root) / name
                    rel = full.relative_to(tmp_dir)
                    info = zipfile.ZipInfo(str(rel))
                    info.external_attr = (os.stat(full).st_mode & 0xFFFF) << 16
                    info.compress_type = zipfile.ZIP_DEFLATED
                    with open(full, "rb") as fp:
                        zf.writestr(info, fp.read())

        print(f"Done! Re-sign {output_ipa} (keep PlugIns/CodaWidget.appex and do not import extra entitlements).")


if __name__ == "__main__":
    if len(sys.argv) != 4:
        print(f"Usage: {sys.argv[0]} <input.ipa> <CodaCustomOrder.dylib> <output.ipa>")
        sys.exit(1)
    inject_ipa(sys.argv[1], sys.argv[2], sys.argv[3])
