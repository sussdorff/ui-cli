"""Read the actual network before projecting a DHCP pool change or its inverse."""

import ipaddress
import re

from ui_cli.network.client import Network
from ui_cli.network.contract import NetworkError, Object, present, read_request

type Pool = tuple[ipaddress.IPv4Address, ipaddress.IPv4Address]


def network_body(info: Object) -> Object:
    # Preserve the entire PUT payload. Fail schema validation if a newer controller adds
    # a setting we do not understand rather than silently deleting it.
    return present({k: v for k, v in info.items() if k not in {"id", "metadata", "default"}})


def pool(data: Object) -> Pool | None:
    config = data.get("ipv4Configuration") or {}
    dhcp = config.get("dhcpConfiguration") or {}
    if dhcp.get("mode") != "SERVER":
        return None
    pair = dhcp["ipAddressRange"]
    try:
        start, stop = (ipaddress.IPv4Address(pair[k]) for k in ("start", "stop"))
        gateway = ipaddress.IPv4Interface(f"{config['hostIpAddress']}/{config['prefixLength']}")
    except ValueError:
        raise NetworkError("Invalid IPv4 address or subnet for this DHCP pool.") from None
    if not gateway.network.network_address < start <= stop < gateway.network.broadcast_address:
        raise NetworkError("Use an ordered range of usable IPv4 addresses in the network.")
    if start <= gateway.ip <= stop:
        raise NetworkError("The DHCP range must exclude the gateway.")
    return start, stop


def affected(before: Pool | None, after: Pool | None, clients: list[Object]) -> list[Object]:
    """The official client API reports current IPs but no source of address assignment."""
    result = []
    for client in clients:
        try:
            ip = ipaddress.IPv4Address(client.get("ipAddress"))
        except ValueError:
            continue
        if bool(before and before[0] <= ip <= before[1]) != bool(
            after and after[0] <= ip <= after[1]
        ):
            result.append({k: client[k] for k in ("id", "name", "ipAddress")})
    return sorted(result, key=lambda client: client["id"])


def check_clients(
    network: Network, state: Object, body: Object, clients: list[Object] | None = None
) -> None:
    before, after = pool(state["getNetworkDetails"]), pool(body)
    if before != after:
        if clients is None:
            clients = network.get("getConnectedClientOverviewPage", all_pages=True)
        state["affectedClients"] = affected(before, after, clients)


def change(
    network: Network,
    *,
    vlan: int | None,
    name: str | None,
    start: str | None,
    stop: str | None,
    dns: tuple[str | None, ...] = (),
    no_dns: bool = False,
) -> tuple[Object, Object]:
    if not (start or stop or no_dns or any(dns)):
        raise NetworkError("Specify a new DHCP range or DNS setting.")
    if no_dns and any(dns):
        raise NetworkError("Choose either --no-dns or DNS server addresses.")
    networks, clients = network.batch(
        [
            read_request("getNetworksOverviewPage", network.site, all_pages=True, details=True),
            read_request("getConnectedClientOverviewPage", network.site, all_pages=True),
        ]
    )
    if vlan is not None:
        matches = [item for item in networks if item["vlanId"] == vlan]
    else:
        matches = [
            item
            for item in networks
            if name and name.casefold() in (item["id"], item["name"].casefold())
        ]
    if len(matches) != 1:
        raise NetworkError("Expected exactly one matching network. Check VLAN, UUID or exact name.")
    info = matches[0]
    if not info.get("enabled") or pool(info) is None:
        raise NetworkError("An enabled network with an IPv4 DHCP server is required.")
    body = network_body(info)
    ipv4 = body["ipv4Configuration"]
    dhcp = ipv4["dhcpConfiguration"]
    for field, raw in (("start", start), ("stop", stop)):
        if raw is None:
            continue
        if re.fullmatch(r"\.?[0-9]{1,3}", raw):
            if ipv4["prefixLength"] != 24:
                raise NetworkError("Use full IPv4 addresses outside a /24.")
            raw = ipv4["hostIpAddress"].rsplit(".", 1)[0] + "." + raw.removeprefix(".")
        dhcp["ipAddressRange"][field] = raw
    if no_dns:
        dhcp.pop("dnsServerIpAddressesOverride", None)
    if any(dns):
        servers = list(dhcp.get("dnsServerIpAddressesOverride", []))
        for index, value in enumerate(dns):
            if value is not None:
                if index > len(servers):
                    raise NetworkError("DNS server positions must be consecutive.")
                servers[index : index + 1] = [str(ipaddress.IPv4Address(value))]
        dhcp["dnsServerIpAddressesOverride"] = servers
    if network_body(info) == body:
        raise NetworkError("The requested network settings are already active.")
    state = {"getNetworkDetails": info}
    check_clients(network, state, body, clients)
    return state, body


def review(state: Object, body: Object) -> Object:
    def limits(data: Object) -> Object | None:
        pair = pool(data)
        return (
            {
                "start": str(pair[0]),
                "stop": str(pair[1]),
                "capacity": int(pair[1]) - int(pair[0]) + 1,
            }
            if pair
            else None
        )

    return {
        "vlan": state["getNetworkDetails"]["vlanId"],
        "before": limits(state["getNetworkDetails"]),
        "after": limits(body),
        "affectedClients": state["affectedClients"],
        "assignment": "unknown",
        "warning": "Connected clients only. Check IP Leases for manual vs dynamic assignment "
        "and outstanding leases on offline devices before approving.",
    }
