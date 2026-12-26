#!/usr/bin/env python3
"""Create the private GitHub App that registers single-job runners, once.

Opens GitHub with every field filled in. After "Create GitHub App" and "Install", the App's key goes
straight from GitHub to Google Secret Manager. It is never written to disk or printed.

Usage: python3 setup_github_app.py <owner/repo> <gcp project>
"""

import html
import http.server
import json
import secrets
import subprocess
import sys
import urllib.parse
import webbrowser

repo, project = sys.argv[1:3]
state = secrets.token_urlsafe(32)
received = {}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        query = urllib.parse.parse_qs(url.query)
        if url.path == "/":
            port = self.server.server_address[1]
            manifest = json.dumps({
                "name": f"{repo.split('/')[1]}-release-fleet",
                "url": f"https://github.com/{repo}",
                "description": "Registers single-job runners for the release workflow.",
                "redirect_url": f"http://127.0.0.1:{port}/done",
                "public": False,
                # The only permission GitHub accepts for registering a repository's runners.
                "default_permissions": {"administration": "write"},
            })
            self.page(
                f'<form method="post" action="https://github.com/settings/apps/new?state={state}">'
                f'<input type="hidden" name="manifest" value="{html.escape(manifest)}"></form>'
                "<script>document.forms[0].submit()</script>")
        elif url.path == "/done" and secrets.compare_digest(query.get("state", [""])[0], state):
            received["code"] = query["code"][0]
            self.page("Created. Return to the terminal.")
        else:
            self.send_error(404)

    def page(self, body):
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(body.encode())

    def log_message(self, *_):
        pass  # The request line holds the one-time code.


with http.server.HTTPServer(("127.0.0.1", 0), Handler) as server:
    address = f"http://127.0.0.1:{server.server_address[1]}/"
    print(f"Opening {address} to create the App on GitHub.")
    webbrowser.open(address)
    while "code" not in received:
        server.handle_request()

app = json.loads(subprocess.run(
    ["gh", "api", "-X", "POST", f"app-manifests/{received['code']}/conversions"],
    check=True, capture_output=True, text=True).stdout)
subprocess.run(
    ["gcloud", "secrets", "versions", "add", "github-app", f"--project={project}", "--data-file=-"],
    input=json.dumps({"id": app["id"], "pem": app["pem"]}), check=True, text=True)

install = f"{app['html_url']}/installations/new"
print(f"Key stored. Now install the App on {repo} only: {install}")
webbrowser.open(install)
input("Press Return when it is installed. ")
