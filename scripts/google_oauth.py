"""One-time OAuth flow to get a refresh token for Gmail, Calendar, and Drive."""
import http.server
import json
import sys
import urllib.parse
import urllib.request
import webbrowser

CLIENT_ID = "1007165876055-aotrodujcrang4oiu635qfbi54eebv65.apps.googleusercontent.com"
CLIENT_SECRET = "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"
REDIRECT_URI = "http://localhost:8085"
SCOPES = " ".join([
    "https://www.googleapis.com/auth/gmail.readonly",
    "https://www.googleapis.com/auth/gmail.send",
    "https://www.googleapis.com/auth/calendar.readonly",
    "https://www.googleapis.com/auth/calendar.events",
    "https://www.googleapis.com/auth/drive.readonly",
])

HEADLESS = "--headless" in sys.argv

auth_code = None


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        global auth_code
        qs = urllib.parse.urlparse(self.path).query
        params = urllib.parse.parse_qs(qs)
        auth_code = params.get("code", [None])[0]
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(b"<h1>Authorization successful!</h1><p>You can close this tab.</p>")

    def log_message(self, *args):
        pass  # suppress logs


# Build auth URL
auth_url = (
    "https://accounts.google.com/o/oauth2/v2/auth?"
    + urllib.parse.urlencode({
        "client_id": CLIENT_ID,
        "redirect_uri": REDIRECT_URI,
        "response_type": "code",
        "scope": SCOPES,
        "access_type": "offline",
        "prompt": "consent",
    })
)

if HEADLESS:
    print("\n--- Headless OAuth Flow ---")
    print("Open this URL in any browser:\n")
    print(auth_url)
    print("\nAfter you authorize, the browser will redirect to a localhost URL that won't load.")
    print("Copy the FULL URL from the browser address bar and paste it here.\n")
    redirect_url = input("Paste redirect URL: ").strip()
    qs = urllib.parse.urlparse(redirect_url).query
    params = urllib.parse.parse_qs(qs)
    auth_code = params.get("code", [None])[0]
else:
    print(f"\nOpening browser for Google OAuth...\n")
    webbrowser.open(auth_url)
    server = http.server.HTTPServer(("localhost", 8085), Handler)
    print("Waiting for authorization callback on http://localhost:8085 ...")
    server.handle_request()

if not auth_code:
    print("ERROR: No authorization code received.")
    sys.exit(1)

print("Authorization code received. Exchanging for tokens...")

# Exchange code for tokens
token_data = urllib.parse.urlencode({
    "code": auth_code,
    "client_id": CLIENT_ID,
    "client_secret": CLIENT_SECRET,
    "redirect_uri": REDIRECT_URI,
    "grant_type": "authorization_code",
}).encode()

req = urllib.request.Request("https://oauth2.googleapis.com/token", data=token_data)
req.add_header("Content-Type", "application/x-www-form-urlencoded")

with urllib.request.urlopen(req) as resp:
    tokens = json.loads(resp.read().decode())

print("\n=== TOKEN RESPONSE ===")
print(json.dumps(tokens, indent=2))

if "refresh_token" in tokens:
    print(f"\nRefresh token: {tokens['refresh_token']}")
    print("\nSave this refresh token — it provides persistent access.")
else:
    print("\nWARNING: No refresh_token returned. You may need to revoke access and re-authorize.")
