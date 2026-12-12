import shutil, os, subprocess

ROOT = "/home/ubuntu/projects/smsgrid-app"
WORK = "/home/ubuntu/.hermes/cache/scratch/pin72674f3"
shutil.rmtree(WORK, ignore_errors=True)
shutil.copytree(ROOT, WORK, ignore=shutil.ignore_patterns("build", ".git", "android", "linux"))

# The shipped file as it was at 72674f3, nothing else changed.
old = subprocess.run(
    ["git", "show", "72674f3:lib/src/data/store.dart"],
    cwd=ROOT, capture_output=True, text=True, check=True,
).stdout
open(os.path.join(WORK, "lib/src/data/store.dart"), "w").write(old)

env = dict(os.environ)
env["PATH"] = "/home/ubuntu/flutter/bin:" + env.get("PATH", "")
env["TZ"] = os.environ.get("PROVE_TZ", "UTC")
proc = subprocess.run(
    ["/home/ubuntu/flutter/bin/flutter", "test", "test/card_fold_straddle_test.dart"],
    cwd=WORK, capture_output=True, text=True, env=env, timeout=900,
)
out = proc.stdout + proc.stderr
print("exit", proc.returncode)
print("PRE-FIX RESULT:")
for line in out.splitlines():
    if "[E]" in line or line.startswith(("00:0", "Some tests")):
        print(" ", line.strip())
print("Failing:")
seen = []
for ln in out.splitlines():
    if ln.rstrip().endswith("[E]") and ": " in ln:
        name = ln.split(": ", 1)[-1].replace(" [E]", "").strip()
        if not name.startswith("loading ") and name not in seen:
            seen.append(name)
for name in seen:
    print("  -", name)
print("red:", len(seen), "of 11")
print("TAIL:", out.strip().splitlines()[-1])
