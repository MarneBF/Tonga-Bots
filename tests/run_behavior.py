"""Run the TONGA modules under the standalone Luau CLI with a fake game host."""
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MODULES = (
    "Shared/Config", "Server/Behavior", "Server/Commands", "Server/Combat/Perception",
    "Server/Combat/Aiming", "Server/Combat/Weapon", "Server/Combat/Targeting",
    "Server/Objectives/Conquest", "Server/Objectives/RepairVehicles", "Server/Combat/AntiTank",
    "Server/Objectives/Director", "Server/Movement/LocalNav", "Server/Revive",
    "Server/Combat/Firing", "Server/Objectives/Rush", "Server/Supplies",
    "Server/Movement/Driving", "Server/Objectives/SquadLead", "Server/Objectives/init",
)


def main():
    # TONGA's bare and relative module names differ from Luau CLI's require paths.
    with tempfile.TemporaryDirectory() as tmp:
        suite = Path(tmp) / "behavior.luau"
        with suite.open("w", encoding="utf-8") as out:
            out.write("local sources = {}\n")
            for module in MODULES:
                source = (ROOT / (module + ".lua")).read_text(encoding="utf-8-sig")
                out.write(f'sources["{Path(module).name}"] = [====[{source}]====]\n')
            out.write((ROOT / "tests/behavior.luau").read_text(encoding="utf-8"))
        return subprocess.call([sys.argv[1] if len(sys.argv) > 1 else "luau", str(suite)])


if __name__ == "__main__":
    sys.exit(main())
