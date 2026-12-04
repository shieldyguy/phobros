"""Invite someone to the team with access to Phobros only, and put them in the internal
TestFlight group. Safe to run again: after they accept Apple's email, a second run adds them
to the group if the first couldn't. Reads TESTER_EMAIL / TESTER_FIRST / TESTER_LAST from the
environment and never prints the address."""
import os, sys
from urllib.parse import quote
from asc import api

email = os.environ["TESTER_EMAIL"].strip()
first, last = os.environ["TESTER_FIRST"].strip(), os.environ["TESTER_LAST"].strip()
BUNDLE = "com.lunchfirm.phobros"

app = api("GET", f"/v1/apps?filter[bundleId]={BUNDLE}")["data"][0]
groups = api("GET", f"/v1/apps/{app['id']}/betaGroups")["data"]
internal = [g for g in groups if g["attributes"].get("isInternalGroup")]
if not internal:
    sys.exit("No internal TestFlight group exists yet; make one in App Store Connect first.")
group = internal[0]
print("app:", app["attributes"]["name"], "| group:", group["attributes"]["name"])

users = api("GET", f"/v1/users?filter[username]={quote(email)}")["data"]
pending = api("GET", f"/v1/userInvitations?filter[email]={quote(email)}")["data"]
if users:
    print("already on the team")
elif pending:
    print("invitation already sent, waiting for them to accept")
else:
    api("POST", "/v1/userInvitations", {"data": {
        "type": "userInvitations",
        "attributes": {"email": email, "firstName": first, "lastName": last,
                       "roles": ["DEVELOPER"], "allAppsVisible": False, "provisioningAllowed": False},
        "relationships": {"visibleApps": {"data": [{"type": "apps", "id": app["id"]}]}}}})
    print("invitation sent (Developer role, Phobros only)")

if users:
    api("POST", "/v1/betaTesters", {"data": {
        "type": "betaTesters",
        "attributes": {"email": email, "firstName": first, "lastName": last},
        "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": group["id"]}]}}}})
    print("added to the internal group")
else:
    print("run again after they accept to add them to the internal group")
