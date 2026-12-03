"""Builds ScrdsxDumper.lua (the file the loadstring fetches) from src/*.lua.

The parts are glued together in file-name order with nothing added, so they share one Lua scope: a local defined in
an earlier part is visible in every later one, exactly as when it was one file. Keep the number prefixes in order.

    python build.py          write ScrdsxDumper.lua
    python build.py --check  exit 1 if ScrdsxDumper.lua is not what src/ builds to (run before committing)
"""
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent
SRC = ROOT / "src"
OUT = ROOT / "ScrdsxDumper.lua"


def build() -> str:
    parts = sorted(SRC.glob("*.lua"))
    if not parts:
        sys.exit("no src/*.lua files")
    return "".join(p.read_text(encoding="utf-8") for p in parts)


def main() -> None:
    text = build()
    if "--check" in sys.argv:
        current = OUT.read_text(encoding="utf-8") if OUT.exists() else ""
        if current != text:
            sys.exit("ScrdsxDumper.lua is out of date: run python build.py")
        print("ScrdsxDumper.lua is up to date")
        return
    OUT.write_text(text, encoding="utf-8", newline="\n")
    print(f"wrote {OUT.name}: {text.count(chr(10))} lines from {len(sorted(SRC.glob('*.lua')))} parts")


if __name__ == "__main__":
    main()
