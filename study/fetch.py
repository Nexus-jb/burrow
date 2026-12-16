# SPDX-License-Identifier: Apache-2.0
"""Fetches public issues that hold crash reports: the issue, its comments,
its timeline, and the files attached to them.

Usage: fetch.py <list of issue links> <work directory>
Needs the gh command and GH_TOKEN.
"""

import io
import json
import os
import re
import subprocess
import sys
import time
import zipfile

ISSUE = re.compile(r"https://github\.com/([^/\s]+)/([^/\s]+)/issues/(\d+)")
ATTACHMENT = re.compile(
    r"https://github\.com/(?:user-attachments/files|[^/\s]+/[^/\s]+/files)/\d+/[^\s)\]>\"']+"
    r"|https://gist\.github\.com/[^/\s]+/[0-9a-f]+"
    r"|https://pastebin\.com/(?:raw/)?[A-Za-z0-9]{8}\b"
)
MAX_SIZE = 30 * 1024 * 1024


def wait_for_rate_limit(needed=20):
    """Sleeps until the token can make `needed` more requests. A workflow's
    token can make about 1000 an hour, fewer than a long list needs."""
    result = subprocess.run(["gh", "api", "rate_limit", "--jq", ".resources.core"], capture_output=True, text=True)
    if result.returncode != 0:
        return
    core = json.loads(result.stdout)
    if core.get("remaining", needed) >= needed:
        return
    delay = max(0, core.get("reset", 0) - time.time()) + 5
    print(f"  waiting {delay:.0f} s for the rate limit", flush=True)
    time.sleep(delay)


def gh(path, paginate=False):
    command = ["gh", "api", "-H", "Accept: application/vnd.github+json", path]
    if paginate:
        command[2:2] = ["--paginate", "--jq", ".[]"]
    for _ in range(3):
        result = subprocess.run(command, capture_output=True, text=True)
        if result.returncode == 0 or "rate limit" not in (result.stderr + result.stdout).lower():
            break
        wait_for_rate_limit(needed=1000)
    if result.returncode != 0:
        print(f"  {path}: {result.stderr.strip()[:200]}")
        return [] if paginate else None
    if paginate:
        return [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
    return json.loads(result.stdout)


def download(url):
    match = re.match(r"https://gist\.github\.com/[^/]+/([0-9a-f]+)", url)
    if match:
        gist = gh(f"gists/{match.group(1)}") or {}
        return [(name, (f.get("content") or "").encode()) for name, f in (gist.get("files") or {}).items()]
    match = re.match(r"https://pastebin\.com/(?:raw/)?([A-Za-z0-9]{8})", url)
    if match:
        url = f"https://pastebin.com/raw/{match.group(1)}"
    result = subprocess.run(
        ["curl", "-sSfL", "--max-time", "120", "--max-filesize", str(MAX_SIZE), url], capture_output=True
    )
    if result.returncode != 0:
        print(f"  {url}: download failed ({result.returncode})")
        return []
    name = url.rstrip("/").split("/")[-1]
    data = result.stdout
    if name.lower().endswith(".zip") or data[:4] == b"PK\x03\x04":
        try:
            files = []
            with zipfile.ZipFile(io.BytesIO(data)) as archive:
                for entry in archive.infolist():
                    if entry.is_dir() or entry.file_size > MAX_SIZE or "__MACOSX" in entry.filename:
                        continue
                    files.append((f"{name}--{os.path.basename(entry.filename)}", archive.read(entry)))
            return files
        except zipfile.BadZipFile:
            pass
    return [(name, data)]


def safe(name):
    return re.sub(r"[^A-Za-z0-9._@-]", "_", name)[:120] or "file"


def main():
    links, work = sys.argv[1], sys.argv[2]
    with open(links) as handle:
        issues = [ISSUE.search(line) for line in handle if not line.startswith("#")]
    for match in filter(None, issues):
        try:
            fetch(work, *match.groups())
        except Exception as error:  # One broken issue must not stop the rest.
            print(f"  failed: {type(error).__name__}: {error}", flush=True)


def fetch(work, owner, repo, number):
    wait_for_rate_limit()
    directory = os.path.join(work, f"{owner}_{repo}_{number}")
    print(f"{owner}/{repo}#{number}", flush=True)
    issue = gh(f"repos/{owner}/{repo}/issues/{number}")
    if not issue:
        return
    os.makedirs(os.path.join(directory, "texts"), exist_ok=True)
    os.makedirs(os.path.join(directory, "files"), exist_ok=True)
    meta = {key: issue.get(key) for key in ("html_url", "title", "state", "state_reason", "created_at", "closed_at")}
    meta["author"] = (issue.get("user") or {}).get("login")
    meta["labels"] = [label.get("name") for label in issue.get("labels") or []]
    texts = [("000-body", meta["author"], issue.get("body") or "")]
    for index, comment in enumerate(gh(f"repos/{owner}/{repo}/issues/{number}/comments", paginate=True), 1):
        login = (comment.get("user") or {}).get("login") or "unknown"
        texts.append((f"{index:03d}-{safe(login)}", login, comment.get("body") or ""))
    for name, login, text in texts:
        with open(os.path.join(directory, "texts", f"{name}.md"), "w") as handle:
            handle.write(f"<!-- by {login} -->\n{text}")
    timeline = gh(f"repos/{owner}/{repo}/issues/{number}/timeline", paginate=True)
    meta["timeline"] = [
        {
            "event": event.get("event"),
            "actor": (event.get("actor") or {}).get("login"),
            "commit_id": event.get("commit_id"),
            "source": ((event.get("source") or {}).get("issue") or {}).get("html_url"),
        }
        for event in timeline
        if event.get("event") in ("closed", "referenced", "cross-referenced", "reopened")
    ]
    with open(os.path.join(directory, "issue.json"), "w") as handle:
        json.dump(meta, handle, indent=1)
    seen = set()
    for _, _, text in texts:
        for url in ATTACHMENT.findall(text):
            if url in seen:
                continue
            seen.add(url)
            for name, data in download(url):
                with open(os.path.join(directory, "files", safe(name)), "wb") as handle:
                    handle.write(data)


if __name__ == "__main__":
    main()
