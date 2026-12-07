# SPDX-License-Identifier: Apache-2.0
"""Finds crash reports in fetched issue texts and attachments.

Writes every report it finds as a JSON .ips file (bug type 309), the only
format Burrow's analyzer reads. A report that is already JSON is written as
it is. A report in the older text format, or one a viewer converted to text,
is rebuilt as JSON from its header, its crashed thread, its last exception
backtrace and its binary images; the rebuilt body carries
"_converted_from_text": true.

Usage: extract.py <work directory written by fetch.py>
"""

import json
import os
import re
import sys

HEX = r"0x[0-9a-fA-F]+"
IMAGE_LINE = re.compile(
    r"^\s*(" + HEX + r")\s*-\s*(" + HEX + r")\s+(?:\+\s*)?(.+?)\s+"
    r"(arm64e|arm64_32|arm64|armv7s|armv7|x86_64|\?\?\?)\s+<([0-9a-fA-F-]{32,36})>\s+(\S.*?)"
    r"(?:\s+\{.*\})?\s*$"
)
# A frame's address; "???" frames may print it without 0x.
FRAME_LINE = re.compile(r"^\s*(\d+)\s+(?:\+\s*)?(.+?)\s+(0x[0-9a-fA-F]+|0{8,})(?:\s+(.*))?$")
BASE_OFFSET = re.compile(r"^(" + HEX + r")\s*\+\s*(" + HEX + r"|\d+)")
SYMBOL = re.compile(r"^(?://\s*)?(.+?)\s*\+\s*(" + HEX + r"|\d+)\s*(?:\(.*\))?\s*$")


# Where the crash machinery always is, for reports that list only the
# images dpkg owns.
APPLE_PATHS = {
    "libsystem_kernel.dylib": "/usr/lib/system/libsystem_kernel.dylib",
    "libsystem_pthread.dylib": "/usr/lib/system/libsystem_pthread.dylib",
    "libsystem_c.dylib": "/usr/lib/system/libsystem_c.dylib",
    "libc++abi.dylib": "/usr/lib/libc++abi.dylib",
    "libobjc.A.dylib": "/usr/lib/libobjc.A.dylib",
}


def dashed_uuid(text):
    hexdigits = text.replace("-", "").lower()
    if len(hexdigits) != 32:
        return None
    return "-".join([hexdigits[0:8], hexdigits[8:12], hexdigits[12:16], hexdigits[16:20], hexdigits[20:32]])


def number(text):
    return int(text, 16) if text.lower().startswith("0x") else int(text)


def header_value(text, name):
    match = re.search(r"^\s*" + re.escape(name) + r":\s*(.+?)\s*$", text, re.MULTILINE)
    return match.group(1) if match else None


class TextReport:
    """One crash report in the text format."""

    def __init__(self, text):
        self.text = text
        self.images = []
        self.path = header_value(text, "Path")
        self.read_images()
        self.listed = len(self.images)

    def read_images(self):
        start = re.search(r"^Binary Images[^\n]*:\s*$", self.text, re.MULTILINE)
        if not start:
            return
        for line in self.text[start.end():].splitlines():
            match = IMAGE_LINE.match(line)
            if not match:
                if self.images and not line.strip():
                    break
                continue
            base, end, name, _, uuid, path = match.groups()
            self.images.append(
                {
                    "base": int(base, 16),
                    "size": int(end, 16) - int(base, 16) + 1,
                    "name": name.strip(),
                    "uuid": dashed_uuid(uuid),
                    "path": path.strip(),
                }
            )

    def image_at(self, address, name):
        for index, image in enumerate(self.images):
            if image["size"] and image["base"] <= address < image["base"] + image["size"]:
                return index
        for index, image in enumerate(self.images):
            if image["name"] == name or os.path.basename(image["path"] or "") == name:
                return index
        return None

    def unlisted_image(self, name, rest):
        """An image the report's list leaves out (or cut off): known only by
        name, and by path when it is the process itself."""
        match = BASE_OFFSET.match(rest or "")
        path = self.path if self.path and os.path.basename(self.path) == name else APPLE_PATHS.get(name)
        self.images.append(
            {"base": int(match.group(1), 16) if match else 0, "size": 0, "name": name, "uuid": None, "path": path}
        )
        return len(self.images) - 1

    def frame(self, name, address, rest):
        index = self.image_at(address, name)
        frame = {}
        if index is not None and self.images[index]["size"]:
            frame["imageIndex"] = index
            frame["imageOffset"] = address - self.images[index]["base"]
        else:
            frame["imageIndex"] = index if index is not None else self.unlisted_image(name, rest)
            match = BASE_OFFSET.match(rest or "")
            if match:
                frame["imageOffset"] = number(match.group(2))
        match = SYMBOL.match(rest or "")
        if match and not BASE_OFFSET.match(rest or ""):
            frame["symbol"] = match.group(1).strip()
            frame["symbolLocation"] = number(match.group(2))
        return frame

    def frames_after(self, heading):
        match = re.search(r"^" + heading + r".*$", self.text, re.MULTILINE)
        if not match:
            return None
        lines = self.text[match.end():].lstrip("\n").splitlines()
        if lines and lines[0].strip().startswith("("):
            # The older form: a list of addresses.
            frames = []
            for address in re.findall(HEX, lines[0]):
                index = self.image_at(int(address, 16), None)
                frame = {}
                if index is not None:
                    frame = {"imageIndex": index, "imageOffset": int(address, 16) - self.images[index]["base"]}
                frames.append(frame)
            return frames
        frames = []
        for line in lines:
            found = FRAME_LINE.match(line)
            if not found:
                break
            _, name, address, rest = found.groups()
            frames.append(self.frame(name.strip(), int(address, 16) if address.startswith("0x") else 0, rest))
        return frames

    def to_ips(self):
        crashed = self.frames_after(r"Thread \d+ Crashed:")
        thread_name = None
        match = re.search(r"^Thread (\d+) Crashed::?\s*(.*?)\s*$", self.text, re.MULTILINE)
        if match:
            named = re.search(r"^Thread " + match.group(1) + r" name:\s*(.+?)\s*$", self.text, re.MULTILINE)
            thread_name = named.group(1) if named else (match.group(2) or None)
        exception_type = header_value(self.text, "Exception Type")
        termination = header_value(self.text, "Termination Reason") or ""
        watchdog = re.search(r"8badf00d", termination + (header_value(self.text, "Exception Codes") or ""), re.I)
        if crashed is None and watchdog:
            crashed = self.frames_after(r"Thread 0:") or []
        if crashed is None or not self.images:
            return None
        last = self.frames_after(r"Last Exception Backtrace:")
        process = header_value(self.text, "Process") or ""
        process_name = re.sub(r"\s*\[\d+\]\s*$", "", process)
        path = self.path
        main_uuid = None
        for image in self.images:
            if path and image["path"] == path:
                main_uuid = image["uuid"]
        os_version = header_value(self.text, "OS Version")
        header = {
            "bug_type": "309",
            "name": process_name,
            "app_name": process_name,
            "os_version": os_version,
            "slice_uuid": main_uuid,
            "incident_id": header_value(self.text, "Incident Identifier"),
            "bundleID": header_value(self.text, "Identifier"),
        }
        exception = {}
        if exception_type:
            signal = re.search(r"\((SIG\w+)\)", exception_type)
            exception["type"] = exception_type.split(" ")[0]
            if signal:
                exception["signal"] = signal.group(1)
        subtype = header_value(self.text, "Exception Subtype")
        if subtype:
            exception["subtype"] = subtype
        body = {
            "_converted_from_text": True,
            # Unlisted libraries that are not Apple's or the jailbreak's: the
            # list was cut off, and the analyzer cannot place them.
            "_unlisted_tweaks": sorted(
                {
                    i["name"]
                    for i in self.images[self.listed:]
                    if not i["path"] and i["name"].endswith(".dylib") and not i["name"].startswith("lib")
                }
            ),
            "procName": process_name,
            "procPath": path,
            "modelCode": header_value(self.text, "Hardware Model"),
            "exception": exception,
            "usedImages": [
                {"base": i["base"], "size": i["size"], "name": i["name"], "uuid": i["uuid"], "path": i["path"]}
                for i in self.images
            ],
            "threads": [{"triggered": True, "frames": crashed, "name": thread_name}],
            "faultingThread": 0,
        }
        if watchdog:
            body["termination"] = {"code": 0x8BADF00D}
        if last:
            body["lastExceptionBacktrace"] = last
        uncaught = re.search(r"uncaught exception '([^']+)', reason: '(.*?)'", self.text)
        if uncaught:
            body["exceptionReason"] = {"name": uncaught.group(1), "composed_message": uncaught.group(2)}
        return json.dumps(header) + "\n" + json.dumps(body, indent=1)


CR4SHED_FRAME = re.compile(r"^\s*(\d+)\s+(.+?)\s+(" + HEX + r")\s+(" + HEX + r")\s*\+\s*(" + HEX + r"|\d+)\s*(?://\s*(.*))?$")


def cr4shed_reports(text):
    """Reports from Cr4shed and its successors: a call stack, the loaded
    images by path, and the tweak Cr4shed itself blamed."""
    reports = []
    starts = [m.start() for m in re.finditer(r"^Date: .*\n(?:.*\n){0,3}?(?:Process|Bundle id): ", text, re.MULTILINE)]
    for i, start in enumerate(starts):
        segment = text[start : starts[i + 1] if i + 1 < len(starts) else len(text)]
        stack = re.search(r"^Call stack:\s*$", segment, re.MULTILINE)
        loaded = re.search(r"^Loaded images:\s*$", segment, re.MULTILINE)
        if not stack or not loaded:
            continue
        images = []
        for line in segment[loaded.end():].splitlines():
            match = re.match(r"^\s*\d+:\s+(/.+?)(?:\s+\(Version: [^)]*\))?\s*$", line)
            if match:
                path = match.group(1)
                images.append({"name": os.path.basename(path), "path": path, "uuid": None, "base": 0, "size": 0})
            elif images and not line.strip():
                break
        if not images:
            continue
        listed = len(images)
        by_name = {}
        for index, image in enumerate(images):
            by_name.setdefault(image["name"], index)
        frames = []
        for line in segment[stack.end():].lstrip("\n").splitlines():
            match = CR4SHED_FRAME.match(line)
            if not match:
                break
            _, name, _, _, offset, symbol = match.groups()
            name = name.strip()
            index = by_name.get(name)
            if index is None:
                images.append({"name": name, "path": APPLE_PATHS.get(name), "uuid": None, "base": 0, "size": 0})
                index = by_name[name] = len(images) - 1
            frame = {"imageIndex": index, "imageOffset": number(offset)}
            if symbol and symbol.strip() and symbol.strip() != "(null)":
                frame["symbol"] = symbol.strip()
            frames.append(frame)
        if not frames:
            continue
        process = header_value(segment, "Process") or images[0]["name"]
        device = header_value(segment, "Device") or ""
        version = re.search(r"iOS ([\d.]+)", device)
        header = {
            "bug_type": "309",
            "name": process,
            "app_name": process,
            "os_version": f"iPhone OS {version.group(1)}" if version else None,
            "bundleID": header_value(segment, "Bundle id"),
        }
        exception_type = header_value(segment, "Exception type") or ""
        signal = re.search(r"\((SIG\w+)\)", exception_type)
        body = {
            "_converted_from_text": True,
            "_format": "cr4shed",
            "_culprit": header_value(segment, "Culprit"),
            "_unlisted_tweaks": sorted(
                {
                    i["name"]
                    for i in images[listed:]
                    if not i["path"] and i["name"].endswith(".dylib") and not i["name"].startswith("lib")
                }
            ),
            "procName": process,
            "procPath": images[0]["path"],
            "exception": {"type": exception_type.split(" ")[0] or None, "signal": signal.group(1) if signal else None},
            "usedImages": images,
            "threads": [{"triggered": True, "frames": frames, "name": header_value(segment, "Thread name")}],
            "faultingThread": 0,
        }
        reason = header_value(segment, "Reason") or ""
        if reason and not reason.startswith(exception_type.split(" ")[0] or "~"):
            body["exceptionReason"] = {"name": "NSException", "composed_message": reason}
        reports.append(json.dumps(header) + "\n" + json.dumps(body, indent=1))
    return reports


def json_reports(text):
    """JSON reports in a text: a header object on one line, then the body."""
    decoder = json.JSONDecoder()
    found = []
    for match in re.finditer(r"^[ \t]*\{\s*\"[^\"]+\"\s*:", text, re.MULTILINE):
        start = match.start()
        line_end = text.find("\n", start)
        if '"bug_type"' not in text[start : line_end if line_end >= 0 else len(text)]:
            continue
        if any(start < end for _, end in found):
            continue
        try:
            header, end = decoder.raw_decode(text, start)
        except ValueError:
            continue
        if not isinstance(header, dict) or "bug_type" not in header:
            continue
        rest = end
        while rest < len(text) and text[rest] in " \t\r\n":
            rest += 1
        try:
            body, body_end = decoder.raw_decode(text, rest)
        except ValueError:
            # People hide some values as <redacted>, which is not JSON.
            try:
                body, _ = decoder.raw_decode(re.sub(r":\s*<redacted>", ": null", text[rest:]))
                body_end = len(text)
            except ValueError:
                body, body_end = None, end
        if isinstance(body, dict) and "threads" in body and str(header.get("bug_type")) == "309":
            found.append((json.dumps(header) + "\n" + json.dumps(body, indent=1), body_end))
        else:
            found.append((None, end))
    return [report for report, _ in found if report]


def text_reports(text):
    starts = [m.start() for m in re.finditer(r"^\s*Incident Identifier:", text, re.MULTILINE)]
    if not starts and re.search(r"^Binary Images", text, re.MULTILINE):
        starts = [0]
    reports = []
    for i, start in enumerate(starts):
        end = starts[i + 1] if i + 1 < len(starts) else len(text)
        segment = text[start:end]
        if '"usedImages"' in segment:
            continue
        converted = TextReport(segment).to_ips()
        if converted:
            reports.append(converted)
    return reports


def main():
    work = sys.argv[1]
    total = 0
    for issue in sorted(os.listdir(work)):
        directory = os.path.join(work, issue)
        if not os.path.isdir(directory):
            continue
        out = os.path.join(directory, "reports")
        os.makedirs(out, exist_ok=True)
        seen = set()
        for root, _, names in os.walk(directory):
            if root.startswith(out):
                continue
            for name in sorted(names):
                path = os.path.join(root, name)
                try:
                    with open(path, encoding="utf-8", errors="replace") as handle:
                        text = handle.read()
                except OSError:
                    continue
                if name.endswith(".json") and root == directory:
                    continue
                reports = json_reports(text) + text_reports(text) + cr4shed_reports(text)
                for number_in_file, report in enumerate(reports):
                    key = report.split("\n", 1)[1][:2000]
                    if key in seen:
                        continue
                    seen.add(key)
                    label = re.sub(r"[^A-Za-z0-9._-]", "_", os.path.relpath(path, directory))
                    with open(os.path.join(out, f"{label}.{number_in_file}.ips"), "w") as handle:
                        handle.write(report)
                    total += 1
    print(f"{total} reports")


if __name__ == "__main__":
    main()
