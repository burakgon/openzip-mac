#!/usr/bin/env python3
"""Times making and extracting ZIP archives on this Mac: OpenZip against what macOS comes
with (ditto, zip, unzip, bsdtar) and 7-Zip.

Each case gets one run to warm up, which is also checked: the archive must test clean and
hold every file, and what is extracted must be identical to the source. Then five timed
runs; the median counts. Time is wall-clock time of the whole command, starting the
process included. Every tool extracts the same archive: the one zip made of the set.

    bench.py BENCHDIR HELPERS_DIR

run.sh lays out BENCHDIR and runs this.
"""
import json
import os
import platform
import shutil
import statistics
import subprocess
import sys
import time

B, H = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
DATA, OUT = f"{B}/data", f"{B}/out"
OZIP, SZ = f"{H}/ozip", f"{H}/7zz"
RUNS = 5
SETS = ["small", "large", "random"]

MAKERS = {
    "OpenZip": lambda out, s: [OZIP, "a", "-mx=6", "--", out, s],
    "7-Zip": lambda out, s: [SZ, "a", "-tzip", "-mx=5", "-bso0", "-bsp0", "--", out, s],
    "ditto": lambda out, s: ["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", s, out],
    "zip": lambda out, s: ["zip", "-r", "-q", out, s],
    "bsdtar": lambda out, s: ["tar", "--format", "zip", "-cf", out, s],
}
EXTRACTORS = {
    "OpenZip": lambda arc, dst: [OZIP, "x", f"-o{dst}", "--", arc],
    "7-Zip": lambda arc, dst: [SZ, "x", f"-o{dst}", "-y", "-bso0", "-bsp0", "--", arc],
    "ditto": lambda arc, dst: ["ditto", "-x", "-k", arc, dst],
    "unzip": lambda arc, dst: ["unzip", "-q", "-o", arc, "-d", dst],
    "bsdtar": lambda arc, dst: ["tar", "-xf", arc, "-C", dst],
}


def timed(cmd, cwd):
    start = time.perf_counter()
    done = subprocess.run(cmd, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=300)
    elapsed = time.perf_counter() - start
    if done.returncode != 0:
        raise RuntimeError(f"{' '.join(cmd)} exited {done.returncode}: {done.stderr.decode(errors='replace')[-400:]}")
    return elapsed


def files_of(root):
    found = {}
    for folder, _, names in os.walk(root):
        for name in names:
            path = os.path.join(folder, name)
            found[os.path.relpath(path, root)] = os.path.getsize(path)
    return found


def check_archive(path, expected):
    test = subprocess.run(["unzip", "-tq", path], capture_output=True, text=True)
    if test.returncode != 0:
        raise RuntimeError(f"{path} does not test clean: {test.stdout[-300:]}{test.stderr[-300:]}")
    names = subprocess.run(["zipinfo", "-1", path], capture_output=True, text=True, check=True).stdout.split("\n")
    count = sum(1 for n in names if n and not n.endswith("/") and not n.startswith("__MACOSX/"))
    if count != expected:
        raise RuntimeError(f"{path} holds {count} files, not {expected}")


def check_tree(source, extracted):
    diff = subprocess.run(["diff", "-rq", source, extracted], capture_output=True, text=True)
    if diff.returncode != 0:
        raise RuntimeError(f"{extracted} differs from {source}: {diff.stdout[:400]}")


def measure(make_cmd, cwd, before, check):
    before()
    times = [timed(make_cmd(), cwd)]
    check()
    for _ in range(RUNS):
        before()
        times.append(timed(make_cmd(), cwd))
    timed_runs = times[1:]
    return {"median": statistics.median(timed_runs), "runs": timed_runs, "warmup": times[0]}


def version(cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=20).stdout.strip().split("\n")
    except Exception as error:  # noqa: BLE001
        return [str(error)]


results = {
    "machine": {
        "chip": version(["sysctl", "-n", "machdep.cpu.brand_string"])[0],
        "cores": version(["sysctl", "-n", "hw.ncpu"])[0],
        "performance_cores": version(["sysctl", "-n", "hw.perflevel0.physicalcpu"])[0],
        "memory_gb": int(version(["sysctl", "-n", "hw.memsize"])[0]) // 2**30,
        "macos": platform.mac_ver()[0],
    },
    "tools": {
        "OpenZip": version(["/usr/libexec/PlistBuddy", "-c", "Print :CFBundleShortVersionString",
                            os.path.join(H, "..", "Info.plist")]),
        "7-Zip": [l for l in version([SZ]) if l.startswith("7-Zip")][:1],
        "zip": version(["zip", "-v"])[1:2],
        "unzip": version(["unzip", "-v"])[:1],
        "bsdtar": version(["tar", "--version"]),
    },
    "sets": {},
}
print(json.dumps(results["machine"]), json.dumps(results["tools"]), sep="\n", flush=True)

for name in SETS:
    source = os.path.join(DATA, name)
    files = files_of(source)
    entry = {"files": len(files), "bytes": sum(files.values()), "make": {}, "extract": {}}
    results["sets"][name] = entry
    print(f"\n== {name}: {len(files)} files, {sum(files.values()) / 1e6:.0f} MB", flush=True)

    for tool, command in MAKERS.items():
        archive = os.path.join(OUT, f"{name}.zip")

        def clear(archive=archive):
            if os.path.exists(archive):
                os.remove(archive)

        result = measure(lambda: command(archive, name), DATA, clear, lambda: check_archive(archive, len(files)))
        result["size"] = os.path.getsize(archive)
        entry["make"][tool] = result
        print(f"  make    {tool:12} {result['median']:8.3f} s   {result['size'] / 1e6:8.1f} MB", flush=True)
        clear()

    common = os.path.join(OUT, f"{name}-common.zip")
    if os.path.exists(common):
        os.remove(common)
    subprocess.run(["zip", "-r", "-q", common, name], cwd=DATA, check=True)
    entry["extract_source"] = {"made_by": "zip -r", "size": os.path.getsize(common)}

    for tool, command in EXTRACTORS.items():
        destination = os.path.join(OUT, f"{name}-x")

        def empty(destination=destination):
            shutil.rmtree(destination, ignore_errors=True)
            os.makedirs(destination)

        result = measure(lambda: command(common, destination), OUT, empty,
                         lambda: check_tree(source, os.path.join(destination, name)))
        entry["extract"][tool] = result
        print(f"  extract {tool:12} {result['median']:8.3f} s", flush=True)
        shutil.rmtree(destination, ignore_errors=True)
    os.remove(common)

with open(os.path.join(B, "results.json"), "w") as handle:
    json.dump(results, handle, indent=1)
print("\nBENCH DONE", flush=True)
