"""GET-only Python transport and process boundary for the macOS approval tool."""

import json
import os
import platform
import re
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

import httpx

from ui_cli import config
from ui_cli.network.contract import (
    MASK,
    PRIVATE_FIELDS,
    NetworkError,
    Object,
    catalog,
    describe,
    identifier,
    plan_bytes,
    read_request,
)

BASE = "/proxy/network/integration"


def redact(value: Any, *, operation: str | None = None) -> Any:
    if isinstance(value, dict):
        result = {}
        for field, child in value.items():
            public_code = operation == "getCountries" and field == "code"
            if field.lower() in PRIVATE_FIELDS and not public_code:
                result[field] = MASK
            else:
                result[field] = redact(child, operation=operation)
        return result
    if isinstance(value, list):
        return [redact(v, operation=operation) for v in value]
    return value


def origin(value: str) -> str:
    try:
        parts = urlsplit(value)
        if (
            parts.scheme != "https"
            or not parts.hostname
            or not re.fullmatch(r"[a-zA-Z0-9.:\[\]-]+", parts.netloc)
            or parts.path not in ("", "/")
            or parts.query
            or parts.fragment
            or parts.port == 0
            or value.rstrip("/") != "https://" + parts.netloc
        ):
            raise ValueError
        return "https://" + parts.netloc.lower()
    except ValueError:
        raise NetworkError("Use an HTTPS controller origin without credentials or path.") from None


def helper_path() -> Path:
    return Path.home() / "Library/Application Support/ui-cli/unifi-approval"


def install_helper() -> Object:
    if sys.platform != "darwin" or platform.machine() not in ("arm64", "x86_64"):
        raise NetworkError("The approval helper requires macOS 14+ and Secure Enclave.")
    sources = Path(__file__).parents[1] / "approval/Sources/UniFiApproval"
    dest = helper_path()
    dest.parent.mkdir(parents=True, mode=0o700, exist_ok=True)
    env = {"HOME": str(Path.home()), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        binary = Path(tmp) / dest.name
        try:
            subprocess.run(
                [
                    "/usr/bin/xcrun",
                    "swiftc",
                    "-O",
                    "-parse-as-library",
                    "-target",
                    f"{platform.machine()}-apple-macos14.0",
                    *sorted(sources.glob("*.swift")),
                    "-o",
                    binary,
                ],
                check=True,
                env=env,
            )
            subprocess.run(
                [
                    "/usr/bin/codesign",
                    "--force",
                    "--sign",
                    "-",
                    "--options",
                    "runtime",
                    "--identifier",
                    "de.cognovis.ui-cli.approval",
                    binary,
                ],
                check=True,
                env=env,
            )
            subprocess.run(
                ["/usr/bin/codesign", "--verify", "--strict", binary],
                check=True,
                env=env,
            )
        except subprocess.CalledProcessError:
            raise NetworkError("Helper build failed. Check Xcode Command Line Tools.") from None
        binary.chmod(0o700)
        _session("lock", {})
        binary.replace(dest)
    return {"installed": str(dest), "version": catalog()["version"]}


def _session(action: str, message: Object) -> Object:
    """One local connection per decision. The helper owns authentication and HTTP."""
    import fcntl

    folder = helper_path().parent
    endpoint = folder / "reads-v2.sock"
    start = action in {"read", "leases"}
    inactive = {"locked": True} if action == "lock" else {"readSessionSeconds": 0}
    with socket.socket(socket.AF_UNIX) as peer:
        # Only serialize startup. An explicit lock must also interrupt a pending review.
        directory = os.open(folder, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            info = os.fstat(directory)
            if info.st_uid != os.getuid() or info.st_mode & 0o022:
                raise NetworkError("Unsafe approval helper directory.")
            fcntl.flock(directory, fcntl.LOCK_EX)
            if not start and not endpoint.exists():
                return inactive
            try:
                peer.connect(str(endpoint))
            except FileNotFoundError, ConnectionRefusedError:
                if not start:
                    return inactive
                if endpoint.exists():
                    if not stat.S_ISSOCK(endpoint.lstat().st_mode):
                        raise NetworkError("Invalid read session endpoint.")
                    endpoint.unlink()
                with socket.socket(socket.AF_UNIX) as listener:
                    listener.bind(str(endpoint))
                    endpoint.chmod(0o600)
                    listener.listen(4)
                    subprocess.Popen(
                        [helper_path(), "read-session"],
                        stdin=listener,
                        stdout=subprocess.DEVNULL,
                        stderr=subprocess.DEVNULL,
                        start_new_session=True,
                        env={"HOME": str(Path.home()), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"},
                    )
                    peer.connect(str(endpoint))
        finally:
            os.close(directory)
        peer.settimeout(610 if start else 5)
        peer.sendall(plan_bytes({"action": action, "input": message}))
        peer.shutdown(socket.SHUT_WR)
        with peer.makefile("rb") as stream:
            try:
                reply = json.load(stream)
            except ValueError, RecursionError:
                raise NetworkError("Read session ended. Check ui api status.") from None
        if not isinstance(reply, dict):
            raise NetworkError("Invalid read session response.")
        if "error" in reply:
            raise NetworkError(reply["error"])
        return reply


def native(action: str, message: Object) -> Object:
    if sys.platform != "darwin" or not helper_path().is_file():
        raise NetworkError("Run 'ui api install-helper' on a Mac with Secure Enclave first.")
    # No PATH lookup, secrets, proxy settings or loader overrides from the CLI environment.
    try:
        if action in {"read", "leases", "lock"}:
            return _session(action, message)
        if action == "enroll":
            _session("lock", {})
        with ExitStack() as stack:
            args: list[str | Path] = [
                helper_path(),
                "apply-reviewed" if action == "apply" else action,
            ]
            descriptors: tuple[int, ...] = ()
            if action == "enroll":
                if sys.stdin is None or sys.stdin.isatty():
                    raise NetworkError("Redirect one API key from a private file or pipe.")
                # The JSON request still uses stdin. Only the helper reads the key.
                fd = os.dup(sys.stdin.fileno())
                stack.callback(os.close, fd)
                descriptors = (fd,)
                args.append(str(fd))
            result = subprocess.run(
                args,
                input=plan_bytes(message),
                pass_fds=descriptors,
                capture_output=True,
                env={"HOME": str(Path.home()), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"},
                check=False,
            )
    except OSError:
        raise NetworkError(
            "Mac helper communication failed. Check its installation and controller state."
        ) from None
    try:
        reply = json.loads(result.stdout)
        if not isinstance(reply, dict):
            raise ValueError
    except ValueError, RecursionError:
        # Neither stream is safe to echo. Report only process metadata and a recovery step.
        problem = "no reply" if not result.stdout.strip() else "an invalid reply"
        recovery = {
            "enroll": "Check 'ui api status' for enrollment before trying again.",
            "apply": "A change may have been sent. Check the console before retrying.",
        }.get(action, "Check the helper installation.")
        message_text = f"Mac helper exited with {problem} ({result.returncode}). {recovery}"
        raise NetworkError(message_text) from None
    if result.returncode or "error" in reply:
        raise NetworkError(reply.get("error", "Approval failed. Check controller state."))
    if action == "status" and (
        reply.get("approvalPolicy") != "deviceOwnerAuthentication"
        or reply.get("enrollmentInput") != "key-stdin"
        or reply.get("reviewVersion") != 2
    ):
        reply["approvalReady"] = False
        reply["helperUpdateRequired"] = True
        reply["approvalHint"] = "Run 'ui api install-helper' to update Mac approval and setup."
    elif action == "status":
        reply["readSessionSeconds"] = _session("status", {})["readSessionSeconds"]
    return reply


class Network:
    """A read-only key is optional. The default uses one protected native read per batch."""

    def __init__(self, site: str | None = None) -> None:
        settings = config.settings
        self.key = settings.network_read_key
        if self.key:
            self.controller = origin(settings.controller_url)
            self.site = (
                identifier(site or settings.network_site_id)
                if (site or settings.network_site_id)
                else None
            )
        else:
            profile = native("status", {})
            if profile.get("helperUpdateRequired"):
                raise NetworkError(profile["approvalHint"])
            if profile.get("reenrollmentRequired"):
                raise NetworkError(profile["enrollmentHint"])
            if not profile.get("enrolled"):
                raise NetworkError(
                    "Run 'ui api enroll --key-stdin' or configure a dedicated read-only key."
                )
            self.controller = origin(profile["controller"])
            self.site = identifier(profile["siteId"])
            if site and self.site != identifier(site):
                raise NetworkError("Site differs from the enrolled site.")

    def get(
        self, operation: str, params: dict[str, str] | None = None, *, all_pages: bool = False
    ) -> Any:
        request = read_request(operation, self.site, params, all_pages=all_pages)
        return self.batch([request])[0]

    def batch(self, requests: list[Object]) -> list[Any]:
        if not self.key:
            reply = native(
                "read",
                {
                    "controller": self.controller,
                    "siteId": self.site,
                    "requests": requests,
                    "version": catalog()["version"],
                },
            )
            results = reply.get("results")
            if not isinstance(results, list) or len(results) != len(requests):
                raise NetworkError("Incomplete native response.")
            return results
        try:
            ca_file = config.settings.network_ca_file or None
            with httpx.Client(
                verify=ssl.create_default_context(cafile=ca_file),
                headers={"X-API-Key": self.key, "Accept": "application/json"},
                timeout=config.settings.timeout,
                trust_env=False,
                follow_redirects=False,
            ) as client:
                return [self._read(client, request) for request in requests]
        except httpx.HTTPError, ValueError, OSError, UnicodeError:
            raise NetworkError("Network read failed. Check HTTPS trust and read access.") from None

    def _read(self, client: httpx.Client, request: Object) -> Any:
        op = request["operation"]
        checked = read_request(
            op,
            self.site,
            request["parameters"],
            all_pages=request["all"],
            details=request["details"],
        )
        args = checked["parameters"].copy()
        path = describe(op)["path"].replace("{siteId}", self.site or "")
        for key in list(args):
            if "{" + key + "}" in path:
                path = path.replace("{" + key + "}", args.pop(key))
        items: list[Any] = []
        while True:
            if checked["all"]:
                args.update(offset=str(len(items)), limit="100")
            response = client.get(self.controller + BASE + path, params=args)
            if not response.is_success:
                raise NetworkError(f"{op} returned HTTP {response.status_code}.")
            page = redact(response.json(), operation=op)
            if not checked["all"]:
                return page
            if (
                not isinstance(page, dict)
                or not isinstance(page.get("data"), list)
                or page.get("offset") != len(items)
                or not isinstance(page.get("totalCount"), int)
                or page.get("count") != len(page["data"])
            ):
                raise NetworkError("Invalid UniFi pagination response.")
            items.extend(page["data"])
            if len(items) == page["totalCount"]:
                break
            if not page["data"] or len(items) > page["totalCount"] or len(items) >= 100_000:
                raise NetworkError("Incomplete result. Refusing to use a partial snapshot.")
        if checked["details"]:
            return [
                self._read(
                    client,
                    read_request("getNetworkDetails", self.site, {"networkId": network["id"]}),
                )
                for network in items
            ]
        return items
