"""Uploads an .ipa to App Store Connect / TestFlight with the Build Uploads API.

    python3 scripts/upload_build.py path/to/App.ipa [--wait SECONDS]

Sends just the binary; Xcode's own uploader also waits on two server-side "analysis" round
trips first, which is most of a minute and a half for an app this size. Done as soon as Apple
has the build and starts processing it, like Xcode. Processing itself takes minutes, so the
verdict on earlier builds is printed at the start of each run instead; --wait SECONDS keeps
watching this one. Exits non-zero if Apple rejects the build, and exits 3 if nothing was
committed (safe to retry another way)."""
import hashlib, plistlib, sys, time, urllib.error, urllib.request, zipfile
from urllib.parse import quote
from asc import api

t0 = time.time()
def say(msg):
    print(f"[{time.time() - t0:5.1f}s] {msg}", flush=True)

ipa = sys.argv[1]
wait = int(sys.argv[sys.argv.index("--wait") + 1]) if "--wait" in sys.argv else 0

with zipfile.ZipFile(ipa) as z:
    name = next(n for n in z.namelist() if n.count("/") == 2 and n.endswith(".app/Info.plist"))
    info = plistlib.loads(z.read(name))
bundle_id, version, build = info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"]
blob = open(ipa, "rb").read()
say(f"{bundle_id} {version} ({build}), {len(blob) / 1e6:.1f} MB")

upload = None
q = lambda s: quote(s, safe="=&,-")
def bail(msg):
    print(msg)
    if upload:  # leave nothing half-made behind for the fallback uploader to trip over
        try:
            api("DELETE", f"/v1/buildUploads/{upload['id']}", tries=1)
        except SystemExit:
            pass
    sys.exit(3)

try:
    apps = [a for a in api("GET", "/v1/apps?" + q(f"filter[bundleId]={bundle_id}&fields[apps]=bundleId"))["data"]
            if a["attributes"]["bundleId"] == bundle_id]
    if not apps:
        bail(f"No app with bundle id {bundle_id} in App Store Connect.")
    app = apps[0]["id"]
    try:  # how the last few builds fared; never a reason to stop
        for b in api("GET", "/v1/builds?" + q(f"filter[app]={app}&sort=-uploadedDate&limit=3&fields[builds]=version,processingState"))["data"]:
            print(f"  earlier build {b['attributes'].get('version')}: {b['attributes'].get('processingState')}")
        attempts = api("GET", f"/v1/apps/{app}/buildUploads?" + q("limit=200&fields[buildUploads]=cfBundleVersion,state,createdDate"))["data"]
        attempts.sort(key=lambda u: u["attributes"].get("createdDate") or "")
        done = [u for u in attempts if (u["attributes"].get("state") or {}).get("state") != "AWAITING_UPLOAD"]
        if done and done[-1]["attributes"]["state"].get("state") == "FAILED":
            for d in done[-1]["attributes"]["state"].get("errors") or []:
                print(f"::warning::Build {done[-1]['attributes'].get('cfBundleVersion')} was rejected by App Store Connect: {d.get('code')}: {d.get('description')}")
    except SystemExit as e:
        attempts = []
        print(f"  (could not list earlier builds: {e.code})")
    upload = api("POST", "/v1/buildUploads", {"data": {
        "type": "buildUploads",
        "attributes": {"cfBundleShortVersionString": version, "cfBundleVersion": build, "platform": "IOS"},
        "relationships": {"app": {"data": {"type": "apps", "id": app}}}}})["data"]
    file = api("POST", "/v1/buildUploadFiles", {"data": {
        "type": "buildUploadFiles",
        "attributes": {"assetType": "ASSET", "fileName": ipa.rsplit("/", 1)[-1], "fileSize": len(blob), "uti": "com.apple.ipa"},
        "relationships": {"buildUpload": {"data": {"type": "buildUploads", "id": upload["id"]}}}}})["data"]
    say("Reserved upload")
    for op in file["attributes"]["uploadOperations"]:
        part = blob[op["offset"]:op["offset"] + op["length"]]
        headers = {h["name"]: h["value"] for h in op.get("requestHeaders") or []}
        for attempt in range(3):
            try:
                # The upload URL is pre-signed; it must not be logged and takes no token.
                urllib.request.urlopen(urllib.request.Request(op["url"], data=part, method=op["method"], headers=headers), timeout=300).read()
                break
            except (urllib.error.URLError, TimeoutError) as e:
                if attempt == 2:
                    bail(f"Sending the file failed: {getattr(e, 'code', '')} {getattr(e, 'reason', e)}")
                time.sleep(2)
    say("Sent file")
    api("PATCH", f"/v1/buildUploadFiles/{file['id']}", {"data": {
        "type": "buildUploadFiles", "id": file["id"],
        "attributes": {"uploaded": True, "sourceFileChecksums": {"file": {"hash": hashlib.md5(blob).hexdigest(), "algorithm": "MD5"}}}}})
except SystemExit as e:
    if e.code == 3:
        raise
    bail(str(e.code))
say("Committed; waiting for App Store Connect to accept it")

# Xcode's export reserves an upload slot of its own for this build number and never uses it.
for u in attempts:
    a = u["attributes"]
    if a.get("cfBundleVersion") == build and (a.get("state") or {}).get("state") == "AWAITING_UPLOAD":
        try:
            api("DELETE", f"/v1/buildUploads/{u['id']}", tries=1)
        except SystemExit:
            pass

# From here the build is Apple's. PROCESSING means it was accepted and is on its way to TestFlight.
last = None
while True:
    state = api("GET", f"/v1/buildUploads/{upload['id']}")["data"]["attributes"].get("state") or {}
    if state.get("state") != last:
        last = state.get("state")
        say(f"State: {last}")
        if last == "PROCESSING":
            say("Uploaded package is processing.")
    for kind in ("errors", "warnings", "infos"):
        for d in state.get(kind) or []:
            if last in ("FAILED", "COMPLETE"):
                print(f"  {kind[:-1]}: {d.get('code')}: {d.get('description')}")
    if last == "FAILED":
        sys.exit("Upload failed: App Store Connect rejected the build.")
    if last == "COMPLETE":
        break
    if last == "PROCESSING" and time.time() - t0 > wait:
        break
    if time.time() - t0 > max(wait, 120):
        sys.exit(f"Upload did not start processing in time (state {last}).")
    time.sleep(1 if last != 'PROCESSING' else 5)
say("Upload succeeded.")
