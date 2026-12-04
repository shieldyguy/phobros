"""Uploads an .ipa to App Store Connect / TestFlight with the Build Uploads API.

    python3 scripts/upload_build.py path/to/App.ipa [--wait SECONDS]

Sends just the binary; Xcode's own uploader also waits on two server-side "analysis" round
trips first, which is most of a minute and a half for an app this size. Exits non-zero if Apple
rejects the build, and exits 3 if nothing was committed (safe to retry another way)."""
import hashlib, plistlib, sys, time, urllib.error, urllib.request, zipfile
from urllib.parse import quote
from asc import api

t0 = time.time()
def say(msg):
    print(f"[{time.time() - t0:5.1f}s] {msg}", flush=True)

ipa = sys.argv[1]
wait = int(sys.argv[sys.argv.index("--wait") + 1]) if "--wait" in sys.argv else 180

with zipfile.ZipFile(ipa) as z:
    name = next(n for n in z.namelist() if n.count("/") == 2 and n.endswith(".app/Info.plist"))
    info = plistlib.loads(z.read(name))
bundle_id, version, build = info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"]
blob = open(ipa, "rb").read()
say(f"{bundle_id} {version} ({build}), {len(blob) / 1e6:.1f} MB")

upload = None
def bail(msg):
    print(msg)
    if upload:  # leave nothing half-made behind for the fallback uploader to trip over
        try:
            api("DELETE", f"/v1/buildUploads/{upload['id']}", tries=1)
        except SystemExit:
            pass
    sys.exit(3)

try:
    apps = [a for a in api("GET", f"/v1/apps?{quote('filter[bundleId]')}={quote(bundle_id)}&{quote('fields[apps]')}=bundleId")["data"]
            if a["attributes"]["bundleId"] == bundle_id]
    if not apps:
        bail(f"No app with bundle id {bundle_id} in App Store Connect.")
    upload = api("POST", "/v1/buildUploads", {"data": {
        "type": "buildUploads",
        "attributes": {"cfBundleShortVersionString": version, "cfBundleVersion": build, "platform": "IOS"},
        "relationships": {"app": {"data": {"type": "apps", "id": apps[0]["id"]}}}}})["data"]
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

# From here the build is Apple's. PROCESSING means it was accepted and is on its way to
# TestFlight; keep watching for a while so a rejection turns the run red instead of going unseen.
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
    if time.time() - t0 > wait:
        if last == "PROCESSING":
            say("Still processing; not waiting longer.")
            break
        sys.exit(f"Upload did not start processing within {wait}s (state {last}).")
    time.sleep(3)
say("Upload succeeded.")
