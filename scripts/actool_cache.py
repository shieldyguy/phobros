"""A ccache for actool, Xcode's asset catalog compiler.

    actool_cache.py --real /path/to/actool --cache DIR -- <actool arguments>

On a fresh CI runner the first actool call waits on CoreSimulator mounting its runtime images,
anywhere from 8 seconds to 2 minutes, to produce the same Assets.car as last time. This runs
the real actool once per distinct input and afterwards replays what it wrote and printed.

The key is the Xcode version, the exact arguments, and the contents of every path named in
them. Whatever actool creates or changes at any path named in its arguments is stored. Any
doubt (a failed run, an unreadable entry) falls through to the real tool."""
import hashlib, json, os, plistlib, shutil, subprocess, sys, time

VERSION = "1"
sep = sys.argv.index("--")
opts, args = sys.argv[1:sep], sys.argv[sep + 1:]
real = opts[opts.index("--real") + 1]
cache = opts[opts.index("--cache") + 1]
t0 = time.time()


def run_real():
    return subprocess.run([real] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def emit(out, err, code):
    sys.stdout.buffer.write(out)
    sys.stderr.buffer.write(err)
    sys.stdout.flush()
    sys.exit(code)


def files_under(path):
    """Relative path -> absolute path for a file or everything inside a folder ('' for a file)."""
    if os.path.isfile(path):
        return {"": path}
    found = {}
    for root, dirs, names in os.walk(path):
        dirs.sort()
        for n in sorted(names):
            p = os.path.join(root, n)
            found[os.path.relpath(p, path)] = p
    return found


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        h.update(f.read())
    return h.hexdigest()


def log(what):
    try:
        with open(os.path.join(cache, "log.txt"), "a") as f:
            f.write(f"{what} {time.time() - t0:.1f}s {' '.join(a for a in args if a.startswith('--'))[:160]}\n")
    except OSError:
        pass


try:
    os.makedirs(cache, exist_ok=True)
    with open(os.path.join(real.rsplit("/Developer/", 1)[0], "version.plist"), "rb") as f:
        xcode = plistlib.load(f).get("ProductBuildVersion", "")
    paths = [a for a in args if a.startswith("/")]
    before = {p: {rel: digest(ab) for rel, ab in files_under(p).items()} for p in paths if os.path.exists(p)}
    key = hashlib.sha256(json.dumps([VERSION, xcode, args, before], sort_keys=True).encode()).hexdigest()
    entry = os.path.join(cache, key)
except Exception:
    r = run_real()
    emit(r.stdout, r.stderr, r.returncode)

# Replay.
try:
    if os.path.exists(os.path.join(entry, "done.json")):
        with open(os.path.join(entry, "done.json")) as f:
            done = json.load(f)
        for i, (base, rel) in enumerate(done["files"]):
            dest = os.path.join(base, rel) if rel else base
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            shutil.copyfile(os.path.join(entry, str(i)), dest)
        with open(os.path.join(entry, "stdout"), "rb") as f:
            out = f.read()
        with open(os.path.join(entry, "stderr"), "rb") as f:
            err = f.read()
        log("hit ")
        emit(out, err, 0)
except SystemExit:
    raise
except Exception:
    pass

# Miss: run the real thing and remember what it wrote.
r = run_real()
try:
    if r.returncode == 0:
        tmp = entry + f".tmp{os.getpid()}"
        shutil.rmtree(tmp, ignore_errors=True)
        os.makedirs(tmp)
        files = []
        for p in paths:
            if not os.path.exists(p):
                continue
            for rel, ab in files_under(p).items():
                if before.get(p, {}).get(rel) != digest(ab):
                    shutil.copyfile(ab, os.path.join(tmp, str(len(files))))
                    files.append([p, rel])
        with open(os.path.join(tmp, "stdout"), "wb") as f:
            f.write(r.stdout)
        with open(os.path.join(tmp, "stderr"), "wb") as f:
            f.write(r.stderr)
        with open(os.path.join(tmp, "done.json"), "w") as f:
            json.dump({"files": files}, f)
        shutil.rmtree(entry, ignore_errors=True)
        os.rename(tmp, entry)
    log("miss")
except Exception:
    pass
emit(r.stdout, r.stderr, r.returncode)
