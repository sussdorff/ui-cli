"""Plan official firewall changes and retain legacy read-only table views."""

import ipaddress
from typing import Annotated, Any

import typer

from ui_cli.commands.api import Out, command, emit, private_file, show_plan
from ui_cli.local_client import LocalAPIError, UniFiLocalClient
from ui_cli.network import plans
from ui_cli.network.client import Network
from ui_cli.network.contract import NetworkError, Object, identifier, read_request
from ui_cli.output import (
    OutputFormat,
    console,
    output_csv,
    output_json,
    print_error,
)

app = typer.Typer(name="firewall", help="Firewall rules and groups", no_args_is_help=True)


official = typer.Typer(help="Zone firewall policies and snapshots.", no_args_is_help=True)


# Map user-facing actions to the zone-policy action enum.
ACTION_MAP = {
    "accept": "ALLOW",
    "allow": "ALLOW",
    "drop": "BLOCK",
    "block": "BLOCK",
    "reject": "REJECT",
}

VALID_PROTOCOLS = {"all", "tcp", "udp", "tcp_udp", "icmp", "icmpv6"}


def format_policy_action(action: str) -> tuple[str, str]:
    """Format a policy action with a display color."""
    normalized = (action or "").upper()
    if normalized == "ALLOW":
        return "ALLOW", "green"
    if normalized == "BLOCK":
        return "BLOCK", "red"
    if normalized == "REJECT":
        return "REJECT", "yellow"
    return normalized or "?", "white"


def normalize_action(action: str) -> str:
    """Normalize and validate a firewall action into the policy enum."""
    normalized = ACTION_MAP.get(action.lower())
    if normalized is None:
        valid = ", ".join(sorted(set(ACTION_MAP)))
        raise NetworkError(f"Unsupported action '{action}'. Valid actions: {valid}")
    return normalized


def normalize_protocol(protocol: str) -> str:
    """Normalize and validate a firewall protocol."""
    normalized = protocol.lower().replace("-", "_")
    if normalized in ("any", "*"):
        normalized = "all"
    elif normalized == "both":
        normalized = "tcp_udp"
    if normalized not in VALID_PROTOCOLS:
        valid = ", ".join(sorted(VALID_PROTOCOLS))
        raise NetworkError(f"Unsupported protocol '{protocol}'. Valid protocols: {valid}")
    return normalized


def normalize_policy_ip(value: str | None, label: str) -> str | None:
    """Normalize a single IPv4/IPv6 host address for a zone policy.

    Returns ``None`` for an "any" match. Subnets are rejected because
    zone-based policies created by this CLI match single host IPs; use a
    network/zone match in the UI for whole subnets.
    """
    if value is None or value.strip().lower() in ("", "any", "*"):
        return None

    text = value.strip()
    try:
        network = ipaddress.ip_network(text, strict=False)
    except ValueError as exc:
        raise NetworkError(f"Invalid {label} address '{value}'") from exc

    if network.prefixlen != network.max_prefixlen:
        raise NetworkError(
            f"{label.capitalize()} '{value}' is a subnet. Zone-based policies "
            f"created by this CLI match single host IPs - pass a host address "
            f"(e.g. 192.168.2.120) or use --{label}-zone for a whole zone."
        )
    return str(network.network_address)


def normalize_port(value: str | None, label: str) -> str | None:
    """Normalize a port, list, or range string."""
    if value is None or value.strip().lower() in ("", "any", "*"):
        return None

    parts = [part.strip() for part in value.split(",")]

    for part in parts:
        if "-" in part:
            start, end = part.split("-", 1)
            if not start.isdigit() or not end.isdigit():
                raise NetworkError(f"Invalid {label} port range '{part}'")
            start_int = int(start)
            end_int = int(end)
            if start_int < 1 or end_int > 65535 or start_int > end_int:
                raise NetworkError(f"Invalid {label} port range '{part}'")
        else:
            if not part.isdigit():
                raise NetworkError(f"Invalid {label} port '{part}'")
            port_int = int(part)
            if port_int < 1 or port_int > 65535:
                raise NetworkError(f"Invalid {label} port '{part}'")

    return ",".join(parts)


def format_policy_protocol(policy: dict[str, Any]) -> str:
    """Format a policy protocol for display."""
    protocol = policy.get("protocol", "all")
    if protocol == "all":
        return "any"
    return str(protocol).upper()


def format_policy_endpoint(
    endpoint: dict[str, Any],
    zone_names: dict[str, str],
) -> str:
    """Render a source/destination endpoint as ``zone[:ips][:port]``."""
    zone = zone_names.get(endpoint.get("zone_id", ""), endpoint.get("zone_id", "?"))
    parts = [zone]

    if endpoint.get("matching_target") == "IP" and endpoint.get("ips"):
        parts.append(",".join(endpoint["ips"]))
    elif endpoint.get("matching_target") == "NETWORK":
        parts.append("network")
    elif endpoint.get("matching_target") and endpoint["matching_target"] != "ANY":
        parts.append(str(endpoint["matching_target"]).lower())

    if endpoint.get("port_matching_type") == "SPECIFIC" and endpoint.get("port"):
        parts.append(f"port {endpoint['port']}")

    return ":".join(parts)


@app.command("list")
def list_rules(
    zone: Annotated[
        str | None,
        typer.Option("--zone", "-z", help="Filter by zone name on either side"),
    ] = None,
    show_all: Annotated[
        bool,
        typer.Option("--all", help="Include predefined policies"),
    ] = False,
    output: Annotated[
        OutputFormat,
        typer.Option("--output", "-o", help="Output format"),
    ] = OutputFormat.TABLE,
    verbose: Annotated[
        bool,
        typer.Option("--verbose", "-v", help="Show additional details"),
    ] = False,
) -> None:
    """List zone-based firewall policies."""
    from ui_cli.commands.local.utils import run_with_spinner

    async def _list() -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
        client = UniFiLocalClient()
        policies = await client.get_firewall_policies()
        zones = await client.get_firewall_zones()
        return policies, zones

    try:
        policies, zones = run_with_spinner(_list(), "Fetching firewall policies...")
    except LocalAPIError as e:
        print_error(str(e))
        raise typer.Exit(1)

    zone_names = {z.get("_id", ""): z.get("name", "") for z in zones}

    if not show_all:
        policies = [p for p in policies if not p.get("predefined")]

    if zone:
        zone_lower = zone.lower()

        def matches_zone(policy: dict[str, Any]) -> bool:
            for side in ("source", "destination"):
                zid = policy.get(side, {}).get("zone_id", "")
                if zone_lower in zone_names.get(zid, "").lower():
                    return True
            return False

        policies = [p for p in policies if matches_zone(p)]

    if not policies:
        console.print("[dim]No firewall policies found[/dim]")
        return

    policies.sort(key=lambda p: (p.get("index", 0), p.get("name", "")))

    if output == OutputFormat.JSON:
        output_json(policies)
    elif output == OutputFormat.CSV:
        columns = [
            ("name", "Name"),
            ("action", "Action"),
            ("protocol", "Protocol"),
            ("source", "Source"),
            ("destination", "Destination"),
            ("enabled", "Enabled"),
        ]
        csv_data = []
        for p in policies:
            csv_data.append(
                {
                    "name": p.get("name", ""),
                    "action": p.get("action", ""),
                    "protocol": format_policy_protocol(p),
                    "source": format_policy_endpoint(p.get("source", {}), zone_names),
                    "destination": format_policy_endpoint(p.get("destination", {}), zone_names),
                    "enabled": "Yes" if p.get("enabled", True) else "No",
                }
            )
        output_csv(csv_data, columns)
    else:
        from rich.table import Table

        table = Table(title="Firewall Policies", show_header=True, header_style="bold cyan")
        table.add_column("Name")
        table.add_column("Action")
        table.add_column("Protocol")
        table.add_column("Source")
        table.add_column("Destination")
        if verbose:
            table.add_column("Index")
        table.add_column("Enabled")

        for p in policies:
            name = p.get("name", "(unnamed)")
            action, action_style = format_policy_action(p.get("action", ""))
            protocol = format_policy_protocol(p)
            source = format_policy_endpoint(p.get("source", {}), zone_names)
            destination = format_policy_endpoint(p.get("destination", {}), zone_names)
            enabled = "[green]✓[/green]" if p.get("enabled", True) else "[dim]✗[/dim]"

            row = [
                name,
                f"[{action_style}]{action}[/{action_style}]",
                protocol,
                source,
                destination,
            ]
            if verbose:
                row.append(str(p.get("index", "")))
            row.append(enabled)
            table.add_row(*row)

        console.print(table)
        console.print(f"\n[dim]{len(policies)} policy/policies[/dim]")


@app.command("groups")
def list_groups(
    output: Annotated[
        OutputFormat,
        typer.Option("--output", "-o", help="Output format"),
    ] = OutputFormat.TABLE,
) -> None:
    """List firewall groups (address and port groups)."""
    from ui_cli.commands.local.utils import run_with_spinner

    async def _list() -> list[Object]:
        client = UniFiLocalClient()
        return await client.get_firewall_groups()

    try:
        groups = run_with_spinner(_list(), "Fetching firewall groups...")
    except LocalAPIError as e:
        print_error(str(e))
        raise typer.Exit(1)

    if not groups:
        console.print("[dim]No firewall groups found[/dim]")
        return

    # Sort by type then name
    groups.sort(key=lambda g: (g.get("group_type", ""), g.get("name", "")))

    if output == OutputFormat.JSON:
        output_json(groups)
    elif output == OutputFormat.CSV:
        columns = [
            ("_id", "ID"),
            ("name", "Name"),
            ("group_type", "Type"),
            ("members", "Members"),
        ]
        csv_data = []
        for g in groups:
            members = g.get("group_members", [])
            csv_data.append(
                {
                    "_id": g.get("_id", ""),
                    "name": g.get("name", ""),
                    "group_type": g.get("group_type", ""),
                    "members": ", ".join(members) if members else "",
                }
            )
        output_csv(csv_data, columns)
    else:
        from rich.table import Table

        table = Table(title="Firewall Groups", show_header=True, header_style="bold cyan")
        table.add_column("ID", style="dim")
        table.add_column("Name")
        table.add_column("Type")
        table.add_column("Members")

        for g in groups:
            group_id = g.get("_id", "")
            name = g.get("name", "")
            group_type = g.get("group_type", "")

            # Format type for display
            type_display = group_type.replace("-", " ").title()

            # Format members
            members = g.get("group_members", [])
            if len(members) <= 3:
                members_str = ", ".join(members) if members else "[dim]-[/dim]"
            else:
                members_str = f"{', '.join(members[:3])}... (+{len(members) - 3})"

            table.add_row(group_id, name, type_display, members_str)

        console.print(table)
        console.print(f"\n[dim]{len(groups)} group(s)[/dim]")


def resolve_zone(state: Object, zone: str | None, ip: str | None, side: str) -> str:
    zones = state["getFirewallZones"]
    if zone:
        matches = [z for z in zones if zone.casefold() in (z["id"], z["name"].casefold())]
        if len(matches) == 1:
            return identifier(matches[0]["id"])
        raise NetworkError(f"Unknown firewall zone or ambiguous name. Check --{side}-zone.")
    if not ip:
        raise NetworkError(f"Pass --{side}-zone for a zone-wide match.")
    address = ipaddress.ip_address(ip)
    matching: set[str] = set()
    for network in state.get("getNetworksOverviewPage", []):
        config = network.get(f"ipv{address.version}Configuration") or {}
        subnets = list(config.get("additionalHostIpSubnets") or [])
        if "hostIpAddress" in config:
            subnets.append(f"{config['hostIpAddress']}/{config['prefixLength']}")
        if any(address in ipaddress.ip_network(subnet, strict=False) for subnet in subnets):
            matching.update(z["id"] for z in zones if network["id"] in z["networkIds"])
            if network.get("zoneId"):
                matching.add(network["zoneId"])
    if len(matching) != 1 or not any(z["id"] in matching for z in zones):
        raise NetworkError(f"Could not map {side} IP to a unique zone. Pass --{side}-zone.")
    return identifier(matching.pop())


def endpoint(zone_id: str, ip: str | None, ports: str | None) -> Object:
    result: Object = {"zoneId": zone_id}
    if not ip and not ports:
        return result
    match: Object = {"type": "IP_ADDRESS" if ip else "PORT"}
    if ip:
        match["ipAddressFilter"] = {
            "type": "IP_ADDRESSES",
            "matchOpposite": False,
            "items": [{"type": "IP_ADDRESS", "value": ip}],
        }
    if ports:
        items = []
        for port in ports.split(","):
            start, _, stop = port.partition("-")
            if stop:
                items.append({"type": "PORT_NUMBER_RANGE", "start": int(start), "stop": int(stop)})
            else:
                items.append({"type": "PORT_NUMBER", "value": int(start)})
        match["portFilter"] = {"type": "PORTS", "matchOpposite": False, "items": items}
    result["trafficFilter"] = match
    return result


@official.command("add")
@app.command("add")
@command
def add_rule(
    name: str,
    action: Annotated[str, typer.Option("--action", "-a")] = "allow",
    protocol: Annotated[str, typer.Option("--protocol", "-p")] = "all",
    src: str | None = None,
    dst: str | None = None,
    src_port: str | None = None,
    dst_port: str | None = None,
    src_zone: str | None = None,
    dst_zone: str | None = None,
    logging: bool = False,
    enabled: Annotated[bool, typer.Option("--enabled/--disabled")] = True,
    return_traffic: bool = True,
    out: Out = None,
    dry_run: Annotated[bool, typer.Option("--dry-run", hidden=True)] = False,
    output: Annotated[str, typer.Option("--output", "-o", hidden=True)] = "json",
) -> None:
    """Preview a new policy. Use --out FILE then ui api apply FILE to approve it."""
    if output != "json" or (dry_run and out):
        raise NetworkError("Use JSON output. Omit --out for a dry run.")
    action, protocol = normalize_action(action), normalize_protocol(protocol)
    src, dst = normalize_policy_ip(src, "src"), normalize_policy_ip(dst, "dst")
    src_port, dst_port = normalize_port(src_port, "src"), normalize_port(dst_port, "dst")
    if not name.strip():
        raise NetworkError("A policy name is required.")
    if protocol not in {"tcp", "udp", "tcp_udp"} and (src_port or dst_port):
        raise NetworkError("Port filters require protocol tcp, udp or tcp_udp.")
    versions = {ipaddress.ip_address(ip).version for ip in (src, dst) if ip}
    if protocol in ("icmp", "icmpv6"):
        versions.add(4 if protocol == "icmp" else 6)
    if len(versions) > 1:
        raise NetworkError("Source, destination and protocol must use the same IP family.")
    scope: Object = {"ipVersion": f"IPV{versions.pop()}" if versions else "IPV4_AND_IPV6"}
    if protocol == "tcp_udp":
        scope["protocolFilter"] = {"type": "PRESET", "preset": {"name": "TCP_UDP"}}
    elif protocol != "all":
        scope["protocolFilter"] = {
            "type": "NAMED_PROTOCOL",
            "protocol": {"name": protocol},
            "matchOpposite": False,
        }
    network = Network()
    op = "createFirewallPolicy"
    state = plans.snapshot(
        network,
        op,
        {},
        networks=not src_zone or not dst_zone,
        hosts=tuple(ip for ip in (src, dst) if ip),
    )
    body: Object = {
        "name": name.strip(),
        "action": {"type": action},
        "enabled": enabled,
        "loggingEnabled": logging,
        "ipProtocolScope": scope,
        "source": endpoint(resolve_zone(state, src_zone, src, "src"), src, src_port),
        "destination": endpoint(resolve_zone(state, dst_zone, dst, "dst"), dst, dst_port),
    }
    if action == "ALLOW":
        body["action"]["allowReturnTraffic"] = return_traffic
    show_plan(plans.prepare(network, op, {}, body, expected=state), out)


@official.command("list")
@command
def api_list() -> None:
    """Read every zone policy, including built-in and derived policies."""
    emit(Network().get("getFirewallPolicies", all_pages=True))


@official.command("zones")
@command
def api_zones() -> None:
    """List firewall zones with their network IDs."""
    emit(Network().get("getFirewallZones", all_pages=True))


@official.command("snapshot")
@command
def api_snapshot(out: Out = None) -> None:
    """Collect policies, zones and traffic matching lists for offline inspection."""
    network = Network()
    names = ("getFirewallPolicies", "getFirewallZones", "getTrafficMatchingLists")
    requests = [read_request(op, network.site, all_pages=True) for op in names]
    snapshot = dict(zip(names, network.batch(requests), strict=True))
    data = {"controller": network.controller, "siteId": network.site, **snapshot}
    if out:
        with private_file(out) as stream:
            stream.write(plans.plan_bytes(data))
        emit({"snapshot": str(out.absolute()), "counts": {k: len(v) for k, v in snapshot.items()}})
    else:
        emit(data)


@official.command("set")
@app.command("set")
@command
def set_rule(
    policy_id: str,
    enabled: Annotated[bool | None, typer.Option("--enabled/--disabled")] = None,
    logging: Annotated[bool | None, typer.Option("--logging/--no-logging")] = None,
    name: str | None = None,
    out: Out = None,
) -> None:
    """Plan a rename, enable/disable or logging change while preserving other settings."""
    if enabled is None and logging is None and name is None:
        raise NetworkError("Choose a setting to change.")
    network = Network()
    params = {"firewallPolicyId": identifier(policy_id)}
    if enabled is None and name is None:
        show_plan(
            plans.prepare(network, "patchFirewallPolicy", params, {"loggingEnabled": logging}), out
        )
        return
    op = "updateFirewallPolicy"
    state = plans.snapshot(network, op, params)
    policy = plans.previous(op, params, state)
    if not policy or policy["metadata"]["origin"] != "USER_DEFINED":
        raise NetworkError("Only user-defined policies can be replaced.")
    body = plans.policy_body(policy)
    for key, value in (("name", name), ("enabled", enabled), ("loggingEnabled", logging)):
        if value is not None:
            body[key] = value
    show_plan(plans.prepare(network, op, params, body, expected=state), out)


@official.command("delete")
@app.command("delete")
@command
def delete_rule(policy_id: str, out: Out = None) -> None:
    """Plan a policy deletion. Re-creating a policy gives it a new ID and position."""
    params = {"firewallPolicyId": identifier(policy_id)}
    show_plan(plans.prepare(Network(), "deleteFirewallPolicy", params, None), out)


@official.command("move")
@app.command("move")
@command
def move_rule(
    policy_id: str,
    src_zone: Annotated[str, typer.Option("--src-zone")],
    dst_zone: Annotated[str, typer.Option("--dst-zone")],
    before: str | None = None,
    after: str | None = None,
    out: Out = None,
) -> None:
    """Place a user policy before or after a peer. Supply both zone UUIDs."""
    if bool(before) == bool(after):
        raise NetworkError("Specify exactly one of --before and --after.")
    item, peer = identifier(policy_id), identifier(before or after or "")
    params = {
        "sourceFirewallZoneId": identifier(src_zone),
        "destinationFirewallZoneId": identifier(dst_zone),
    }
    network = Network()
    op = plans.FIREWALL_ORDER
    state = plans.snapshot(network, op, params)
    current = state["getFirewallPolicyOrdering"]["orderedFirewallPolicyIds"]
    sides = {side: [v for v in group if v != item] for side, group in current.items()}
    for group in sides.values():
        if peer in group:
            group.insert(group.index(peer) + int(bool(after)), item)
            break
    else:
        raise NetworkError("Reference policy must be a different policy in the same zone pair.")
    body = {"orderedFirewallPolicyIds": sides}
    show_plan(plans.prepare(network, op, params, body, expected=state), out)
