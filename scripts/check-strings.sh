#!/bin/bash
# Checks that every string LeoTube shows has a translation, and that no
# translation is left over. The compiler lists the strings. Takes a build.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
OUT="$ROOT/.build/strings"
# From scratch: the compiler lists the strings only of files it compiles.
rm -rf "$OUT" "$OUT-build" && mkdir -p "$OUT"

swift build -c release --product LeoTube --scratch-path "$OUT-build" \
  -Xswiftc -emit-localized-strings -Xswiftc -emit-localized-strings-path -Xswiftc "$OUT" >/dev/null

python3 - "$OUT" <<'PY'
import glob, json, plistlib, re, subprocess, sys

used = set()
for path in glob.glob(sys.argv[1] + "/**/*.stringsdata", recursive=True):
    for table in json.load(open(path)).get("tables", {}).values():
        used.update(entry["key"] for entry in table)
# The same in every language: symbols, numbers, the app's name.
used = {k for k in used if re.search(r"[A-Za-z]{2}", re.sub(r"%(lld|@)", "", k)) and k != "LeoTube"} | {"%@, %@"}

ok = True
for path in sorted(glob.glob("Resources/*.lproj/Localizable.strings")):
    if "/en.lproj/" in path: continue
    data = subprocess.run(["plutil", "-convert", "xml1", "-o", "-", path], capture_output=True, check=True).stdout
    strings = plistlib.loads(data)
    def kinds(s): return sorted(re.findall(r"%(?:\d\$)?(lld|@)", s))
    problems = ["missing: " + k for k in sorted(used - strings.keys())] + \
               ["not used: " + k for k in sorted(strings.keys() - used)] + \
               ["different values: " + k for k, v in strings.items() if kinds(k) != kinds(v)]
    print(f"{path}: {len(strings)} strings, {len(problems)} problems")
    for p in problems: print("  " + p)
    ok = ok and not problems
sys.exit(0 if ok else 1)
PY
