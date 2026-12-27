"""DHCP range changes never assume a subnet from the VLAN number."""

import json
from copy import deepcopy

import pytest
from typer.testing import CliRunner

from ui_cli import config
from ui_cli.commands import api
from ui_cli.main import app
from ui_cli.network import dhcp, plans
from ui_cli.network.client import Network
from ui_cli.network.contract import NetworkError

SITE = "00000000-0000-4000-8000-000000000001"
NETWORK = "00000000-0000-4000-8000-000000000060"
INFO = {
    "id": NETWORK,
    "name": "Services",
    "vlanId": 60,
    "management": "GATEWAY",
    "enabled": True,
    "default": False,
    "metadata": {"origin": "USER_DEFINED"},
    "isolationEnabled": True,
    "internetAccessEnabled": False,
    "cellularBackupEnabled": False,
    "mdnsForwardingEnabled": True,
    "ipv4Configuration": {
        "hostIpAddress": "192.168.14.1",
        "prefixLength": 24,
        "autoScaleEnabled": False,
        "dhcpConfiguration": {
            "mode": "SERVER",
            "leaseTimeSeconds": 86400,
            "pingConflictDetectionEnabled": True,
            "dnsServerIpAddressesOverride": ["192.168.14.3"],
            "ipAddressRange": {"start": "192.168.14.6", "stop": "192.168.14.254"},
        },
    },
}
CLIENTS = [
    {"ipAddress": f"192.168.14.{n}", "name": f"host-{n}", "id": f"client-{n:03}"}
    for n in (5, 6, 21, 99, 100, 254)
] + [{"id": "other", "name": "elsewhere", "ipAddress": "192.168.60.21"}, {"name": "offline"}]


def test_leases_use_only_the_approved_helper_and_never_prepare_writes(monkeypatch, tmp_path):
    calls = []

    def read(action, payload):
        calls.append((action, payload))
        return {"vlan": 60, "leases": []}

    monkeypatch.setattr(api, "native", read)
    monkeypatch.setattr(config.settings, "network_read_key", "only-for-official-requests")
    command = ["api", "dhcp", "leases", "--vlan", "60"]
    result = CliRunner().invoke(app, command)
    assert result.exit_code == 0, result.output
    assert json.loads(result.stdout) == {"vlan": 60, "leases": []}
    for extra in (["--out", str(tmp_path / "never")], ["--start", ".100"], ["--stop", ".254"]):
        assert CliRunner().invoke(app, command + extra).exit_code != 0
    assert not list(tmp_path.iterdir())
    assert calls == [("leases", {"vlan": 60, "version": api.catalog()["version"]})]


@pytest.fixture
def live(monkeypatch):
    state = {"getNetworksOverviewPage": [deepcopy(INFO)], "getConnectedClientOverviewPage": CLIENTS}
    monkeypatch.setattr(config.settings, "network_read_key", "test-read")
    monkeypatch.setattr(config.settings, "network_site_id", SITE)
    monkeypatch.setattr(config.settings, "controller_url", "https://gateway.test")

    def reads(self, requests):
        return [deepcopy(state[r["operation"]]) for r in requests]

    monkeypatch.setattr(Network, "batch", reads)
    return state


def test_vlan_preview_checks_affected_addresses_and_preserves_every_other_setting(live, tmp_path):
    path = tmp_path / "pool.plan.json"
    result = CliRunner().invoke(
        app,
        ["api", "dhcp", "--vlan", "60", "--start", ".100", "--stop", ".254", "--out", str(path)],
    )
    assert result.exit_code == 0, result.output
    report = json.loads(result.stdout)["dhcpReview"]
    assert report["after"]["capacity"] == 155
    assert report["before"]["start"] == "192.168.14.6"
    assert report["assignment"] == "unknown"
    assert [entry["name"] for entry in report["affectedClients"]] == [
        "host-6",
        "host-21",
        "host-99",
    ]
    plan = json.loads(path.read_bytes())
    assert plan["operation"] == "updateNetwork"
    assert plan["parameters"] == {"networkId": NETWORK}
    assert plan["expected"]["getNetworkDetails"] == INFO
    assert plan["expected"]["affectedClients"] == report["affectedClients"]
    expected = dhcp.network_body(INFO)
    expected["ipv4Configuration"]["dhcpConfiguration"]["ipAddressRange"]["start"] = "192.168.14.100"
    assert plan["body"] == expected
    assert path.stat().st_mode & 0o777 == 0o600


@pytest.mark.parametrize(
    ("start", "stop"),
    [
        (".1", ".254"),
        (".0", ".254"),
        ("200", "100"),
        (".100", ".255"),
        ("192.168.60.100", ".254"),
        ("1.2.3", ".254"),
    ],
)
def test_bad_pool_never_produces_a_plan(live, start, stop):
    with pytest.raises(NetworkError):
        dhcp.change(Network(), vlan=60, name=None, start=start, stop=stop)


def test_refuse_ambiguous_network_inactive_dhcp_and_ambiguous_suffix(live):
    networks = live["getNetworksOverviewPage"]
    networks.append(deepcopy(INFO))

    def attempt():
        return dhcp.change(Network(), vlan=60, name=None, start=".100", stop=None)

    with pytest.raises(NetworkError, match="exactly one"):
        attempt()
    networks.pop()
    config = networks[0]["ipv4Configuration"]
    config["prefixLength"] = 23
    with pytest.raises(NetworkError, match="outside a /24"):
        attempt()
    config["dhcpConfiguration"] = {"mode": "RELAY"}
    with pytest.raises(NetworkError, match="server"):
        attempt()


def test_generic_network_updates_and_rollback_also_check_clients(live):
    net = Network()
    params = {"networkId": NETWORK}
    live["getNetworkDetails"] = INFO
    body = dhcp.network_body(INFO)
    body["ipv4Configuration"]["dhcpConfiguration"]["ipAddressRange"]["start"] = "192.168.14.100"
    plan = plans.prepare(net, "updateNetwork", params, body)
    assert len(plan["expected"]["affectedClients"]) == 3
    after = {**INFO, **body}
    receipt = {
        "operation": "updateNetwork",
        "controller": net.controller,
        "siteId": net.site,
        "parameters": params,
        "status": "verified",
        "previous": INFO,
        "after": after,
    }
    live["getNetworkDetails"] = after
    inverse = plans.rollback(net, receipt)
    assert inverse["body"] == dhcp.network_body(INFO)
    assert inverse["expected"]["affectedClients"] == plan["expected"]["affectedClients"]
    live["getNetworkDetails"] = {**after, "name": "renamed"}
    with pytest.raises(NetworkError, match="changed"):
        plans.rollback(net, receipt)


def test_existing_networks_update_uses_plan_and_preserves_other_dns(live):
    result = CliRunner().invoke(
        app,
        ["lo", "networks", "update", "services", "--dhcp-start", "100", "--dns2", "192.168.14.4"],
    )
    assert result.exit_code == 0, result.output
    data = json.loads(result.stdout)
    assert data["status"] == "preview"
    assert data["body"]["ipv4Configuration"]["dhcpConfiguration"][
        "dnsServerIpAddressesOverride"
    ] == ["192.168.14.3", "192.168.14.4"]
