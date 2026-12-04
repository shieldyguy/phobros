"""Shows what App Store Connect has for the app: the latest TestFlight builds and how they
processed, and the latest upload attempts with any errors Apple attached to them."""
import sys
from urllib.parse import quote
from asc import api

bundle_id = sys.argv[1] if len(sys.argv) > 1 else "com.lunchfirm.phobros"
q = lambda s: quote(s, safe="=&,-")
apps = [a for a in api("GET", "/v1/apps?" + q(f"filter[bundleId]={bundle_id}&fields[apps]=bundleId"))["data"]
        if a["attributes"]["bundleId"] == bundle_id]
if not apps:
    sys.exit(f"No app with bundle id {bundle_id}")
app = apps[0]["id"]

print("Builds in TestFlight (newest first):")
for b in api("GET", "/v1/builds?" + q(f"filter[app]={app}&sort=-uploadedDate&limit=8&fields[builds]=version,processingState,uploadedDate,expired"))["data"]:
    a = b["attributes"]
    print(f"  build {a.get('version'):>4}  {a.get('processingState'):<11} uploaded {a.get('uploadedDate')}")

print("Upload attempts (newest first):")
ups = api("GET", f"/v1/apps/{app}/buildUploads?" + q("limit=200&fields[buildUploads]=cfBundleVersion,state,createdDate,uploadedDate"))["data"]
ups.sort(key=lambda u: u["attributes"].get("createdDate") or "", reverse=True)
for u in ups[:12]:
    a = u["attributes"]
    st = a.get("state") or {}
    print(f"  build {a.get('cfBundleVersion'):>4}  {st.get('state'):<15} created {a.get('createdDate')}  uploaded {a.get('uploadedDate')}")
    for kind in ("errors", "warnings"):
        for d in st.get(kind) or []:
            print(f"      {kind[:-1]}: {d.get('code')}: {d.get('description')}")
