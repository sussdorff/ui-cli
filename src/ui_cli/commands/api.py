"""Machine-readable interface to the official Network Integration API."""

import json
import os
import sys
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from functools import wraps
from pathlib import Path
from typing import Annotated, Any

import typer

from ui_cli import config
from ui_cli.network import dhcp, plans
from ui_cli.network.client import Network, helper_path, install_helper, native, origin, redact
from ui_cli.network.contract import (
    NetworkError,
    Object,
    body_schema,
    catalog,
    describe,
    identifier,
    validate_body,
)

app = typer.Typer(
    help="Official UniFi Network API. JSON output, macOS approval for changes.",
    no_args_is_help=True,
)

Params = Annotated[list[str] | None, typer.Option("--param", "-p", help="Repeat name=value.")]
Site = Annotated[str | None, typer.Option("--site", help="UniFi site UUID.")]
Out = Annotated[
    Path | None, typer.Option("--out", help="Save a new private plan for ui api apply.")
]


def emit(data: Any) -> None:
    typer.echo(json.dumps(data, ensure_ascii=True, allow_nan=False))


def command[**P](fn: Callable[P, None]) -> Callable[P, None]:
    @wraps(fn)
    def run(*args: P.args, **kwargs: P.kwargs) -> None:
        try:
            fn(*args, **kwargs)
        except (NetworkError, OSError, ValueError, KeyError, TypeError) as error:
            if isinstance(error, NetworkError):
                reason = str(error)
            elif isinstance(error, OSError):
                reason = error.strerror or "File error"
            else:
                reason = "Invalid input or unexpected response. Check 'ui api describe'."
            typer.echo(json.dumps({"error": reason}), err=True)
            raise typer.Exit(1) from None

    return run


def parse_args(values: list[str] | None) -> dict[str, str]:
    result = {}
    for pair in values or []:
        name, sep, value = pair.partition("=")
        if not name or not sep or name in result:
            raise NetworkError("Use each --param name=value exactly once.")
        result[name] = value
    return result


@contextmanager
def private_file(path: Path) -> Iterator[Any]:
    with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as stream:
        try:
            yield stream
        except BaseException:
            if stream.tell() == 0:
                path.unlink(missing_ok=True)
            raise


def show_plan(plan: Object, out: Path | None) -> None:
    summary = plans.preview(plan)
    if out:
        encoded = plans.plan_bytes(plan)
        if len(encoded) > 8_388_608:
            raise NetworkError("Plan exceeds 8 MiB.")
        with private_file(out) as stream:
            stream.write(encoded)
        summary["plan"] = str(out.absolute())
    else:
        summary["status"] = "preview"
    emit(summary)


@app.command("operations")
@command
def operations(group: str | None = None) -> None:
    """Discover operations by group, ID or path. Works offline."""
    entries = [
        {"operation": name, "group": spec["group"], "method": spec["method"], "path": spec["path"]}
        for name, spec in catalog()["operations"].items()
        if not group or group.lower() in f"{name} {spec['group']} {spec['path']}".lower()
    ]
    emit({"version": catalog()["version"], "source": catalog()["source"], "operations": entries})


@app.command("describe")
@command
def describe_command(operation: str) -> None:
    """Show path, query parameters and the JSON Schema for an official request."""
    details = dict(describe(operation))
    if "body" in details:
        details["body"] = body_schema(operation)
    emit({"version": catalog()["version"], "operation": operation, **details})


@app.command("status")
@command
def status() -> None:
    """Report support, enrollment and the API contract, without retrieving a token."""
    info = {
        "version": catalog()["version"],
        "readKeyConfigured": bool(config.settings.network_read_key),
        "helperInstalled": sys.platform == "darwin" and helper_path().is_file(),
    }
    if info["helperInstalled"]:
        info.update(native("status", {}))
    emit(info)


@app.command("lock")
@command
def lock() -> None:
    """End the local read session, including any pending read review."""
    emit(native("lock", {}))


@app.command("install-helper")
@command
def install() -> None:
    """Build and locally sign the bundled macOS 14+ approval tool."""
    emit(install_helper())


@app.command("test-approval")
@command
def test_approval() -> None:
    """Test macOS approval and Secure Enclave locally. No UniFi or saved key access."""
    emit(native("test-approval", {}))


@app.command("enroll")
@command
def enroll(
    controller: Annotated[str | None, typer.Option(help="HTTPS console origin.")] = None,
    key_stdin: Annotated[
        bool, typer.Option("--key-stdin", help="Pass a redirected local API key to the Mac helper.")
    ] = False,
    site: Site = None,
    certificate_sha256: Annotated[
        str | None,
        typer.Option(
            "--certificate-sha256", help="Independently verified leaf certificate SHA-256."
        ),
    ] = None,
) -> None:
    """Enroll using a private input stream and macOS approval. No login or key arguments."""
    site = site or config.settings.network_site_id
    controller = controller or config.settings.controller_url
    if not key_stdin or not controller:
        raise NetworkError("Use --controller https://HOST and --key-stdin with redirected input.")
    emit(
        native(
            "enroll",
            {
                "controller": origin(controller),
                "siteId": identifier(site) if site else None,
                "certificateSHA256": certificate_sha256,
            },
        )
    )


@app.command("get")
@command
def get(
    operation: str,
    param: Params = None,
    site: Site = None,
    all_pages: Annotated[
        bool, typer.Option("--all", help="Collect every page into a JSON array.")
    ] = False,
) -> None:
    """Read an official operation by ID. HTTP methods and paths come from the contract."""
    if describe(operation)["method"] != "GET":
        raise NetworkError("This operation changes state. Use 'ui api plan'.")
    emit(Network(site).get(operation, parse_args(param), all_pages=all_pages))


@app.command("plan")
@command
def plan(
    operation: str,
    param: Params = None,
    site: Site = None,
    body: Annotated[Path | None, typer.Option(help="JSON file or - for stdin.")] = None,
    out: Out = None,
) -> None:
    """Preview a change. Pass --out to keep it for ten minutes pending Mac approval."""
    if describe(operation)["method"] == "GET":
        raise NetworkError("Use 'ui api get' for reads.")
    payload = plans.load_json(body) if body else None
    validate_body(operation, payload)
    show_plan(plans.prepare(Network(site), operation, parse_args(param), payload), out)


@app.command("apply")
@command
def apply_command(
    plan_file: Path,
    receipt: Annotated[Path | None, typer.Option(help="Defaults to PLAN.receipt.json.")] = None,
) -> None:
    """Review in the native window and authorize exactly one request through macOS."""
    plan = plans.load_json(plan_file)
    if str(plan_file) == "-" and not receipt:
        raise NetworkError("Choose --receipt when piping a plan.")
    receipt = receipt or Path(str(plan_file) + ".receipt.json")
    with private_file(receipt) as stream:
        result = plans.apply(plan)
        stream.write(plans.plan_bytes(redact(result)))
    emit({"receipt": str(receipt.absolute()), **redact(result)})
    if result.get("status") not in {"verified", "acknowledged"}:
        raise typer.Exit(2)


@app.command("rollback")
@command
def rollback(receipt: Path, out: Out = None) -> None:
    """Plan a separately approved inverse for a verified firewall or network change."""
    data = plans.load_json(receipt)
    show_plan(plans.rollback(Network(), data), out)


@app.command("dhcp")
@command
def dhcp_command(
    vlan: Annotated[int, typer.Option("--vlan", min=1, max=4009)],
    action: Annotated[str | None, typer.Argument(help="'leases' reads active leases.")] = None,
    start: Annotated[str | None, typer.Option(help="IPv4 or .100 for a /24.")] = None,
    stop: Annotated[str | None, typer.Option(help="IPv4 or .254 for a /24.")] = None,
    out: Out = None,
) -> None:
    """Preview a pool change or read active DHCP leases with 'dhcp leases --vlan ID'."""
    if action is not None:
        if action != "leases" or any(v is not None for v in (start, stop, out)):
            raise NetworkError("Use 'ui api dhcp leases --vlan ID' without pool or plan options.")
        emit(native("leases", {"version": catalog()["version"], "vlan": vlan}))
        return
    network = Network()
    state, body = dhcp.change(network, vlan=vlan, name=None, start=start, stop=stop)
    params = {"networkId": state["getNetworkDetails"]["id"]}
    show_plan(plans.prepare(network, "updateNetwork", params, body, expected=state), out)
