"""Tiny App Store Connect API client for CI. Standard library only (the token is signed with
the openssl that ships on every Mac), so there is nothing to pip install on a fresh runner.
Reads ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8 from the environment; never prints them."""
import base64, json, os, subprocess, tempfile, time, urllib.error, urllib.request

BASE = "https://api.appstoreconnect.apple.com"
_token = None


def _b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=")


def _der_to_raw(der):
    # openssl gives an ASN.1 SEQUENCE of two INTEGERs; a JWT wants r and s as 32 bytes each.
    i = 2 + (der[1] & 0x7F if der[1] & 0x80 else 0)
    out = b""
    for _ in range(2):
        n = der[i + 1]
        out += der[i + 2:i + 2 + n].lstrip(b"\x00").rjust(32, b"\x00")
        i += 2 + n
    return out


def token():
    global _token
    if _token and _token[1] > time.time() + 60:
        return _token[0]
    now = int(time.time())
    head = _b64(json.dumps({"alg": "ES256", "kid": os.environ["ASC_KEY_ID"], "typ": "JWT"}).encode())
    body = _b64(json.dumps({"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 900,
                            "aud": "appstoreconnect-v1"}).encode())
    fd, path = tempfile.mkstemp(suffix=".p8")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(os.environ["ASC_KEY_P8"].strip() + "\n")
        der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", path], input=head + b"." + body,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True).stdout
    finally:
        os.remove(path)
    _token = ((head + b"." + body + b"." + _b64(_der_to_raw(der))).decode(), now + 900)
    return _token[0]


def api(method, path, body=None, tries=3):
    """Call the API and return the parsed JSON ({} when the reply is empty). Exits on an error reply."""
    data = json.dumps(body).encode() if body is not None else None
    for attempt in range(tries):
        headers = {"Authorization": "Bearer " + token()}
        if data is not None:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(BASE + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                raw = r.read()
                return json.loads(raw) if raw else {}
        except urllib.error.HTTPError as e:
            text = e.read().decode(errors="replace")
            if e.code in (429, 500, 502, 503, 504) and attempt + 1 < tries:
                time.sleep(2 * (attempt + 1))
                continue
            raise SystemExit(f"{method} {path} -> {e.code}: {text}")
        except (urllib.error.URLError, TimeoutError) as e:
            if attempt + 1 < tries:
                time.sleep(2 * (attempt + 1))
                continue
            raise SystemExit(f"{method} {path} -> {e}")
