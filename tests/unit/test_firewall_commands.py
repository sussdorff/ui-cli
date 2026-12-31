"""Official zone firewall planning through both CLI entry points."""

import json
from copy import deepcopy

import pytest
from typer.testing import CliRunner

from ui_cli import config
from ui_cli.main import app
from ui_cli.network import plans
from ui_cli.network.client import Network
from ui_cli.network.contract import NetworkError

runner = CliRunner()
SITE, DMZ, LAN, POLICY, PEER, LAST = [f"00000000-0000-4000-8000-{i:012}" for i in range(6)]
ZONES = [
    {"id": DMZ, "name": "Dmz", "networkIds": ["services"]},
    {"id": LAN, "name": "Internal", "networkIds": ["mgmt"]},
]
NETWORKS = [
    {
        "id": "mgmt",
        "zoneId": LAN,
        "ipv4Configuration": {"hostIpAddress": "192.168.2.1", "prefixLength": 24},
    },
    {
        "id": "services",
        "zoneId": DMZ,
        "ipv4Configuration": {"hostIpAddress": "192.168.60.1", "prefixLength": 24},
    },
]
RULE = {
    "id": POLICY,
    "metadata": {"origin": "USER_DEFINED"},
    "index": 4,
    "name": "Service",
    "source": {"zoneId": DMZ},
    "destination": {"zoneId": LAN},
    "action": {"type": "BLOCK"},
    "enabled": True,
    "ipProtocolScope": {"ipVersion": "IPV4"},
    "loggingEnabled": False,
    "reportFlowEnabled": True,
    "schedule": None,
}
ORDER = {
    "orderedFirewallPolicyIds": {
        "beforeSystemDefined": [POLICY, PEER],
        "afterSystemDefined": [LAST],
    }
}


@pytest.fixture
def state(monkeypatch):
    data = deepcopy(
        {
            "getFirewallZones": ZONES,
            "getConnectedClientOverviewPage": [
                {"id": PEER, "name": "Printer", "ipAddress": "192.168.2.120", "uptime": 30},
                {"id": LAST, "name": "Other", "ipAddress": "192.168.2.121"},
            ],
            "getNetworksOverviewPage": NETWORKS,
            "getFirewallPolicies": [RULE],
            "getFirewallPolicyOrdering": ORDER,
        }
    )
    monkeypatch.setattr(config.settings, "network_read_key", "test-read")
    monkeypatch.setattr(config.settings, "controller_url", "https://gateway.test")
    monkeypatch.setattr(config.settings, "network_site_id", SITE)

    def batch(self, requests):
        return [deepcopy(data[r["operation"]]) for r in requests]

    monkeypatch.setattr(Network, "batch", batch)
    return data


def test_add_resolves_hosts_and_only_writes_a_private_plan(state, tmp_path):
    out = tmp_path / "allow.plan.json"
    result = runner.invoke(
        app,
        [
            "lo",
            "firewall",
            "add",
            "Allow printing",
            "--action",
            "accept",
            "--protocol",
            "tcp",
            "--src",
            "192.168.60.63/32",
            "--dst",
            "192.168.2.120/32",
            "--dst-port",
            "631,8000-8002",
            "--logging",
            "--out",
            str(out),
        ],
    )
    assert result.exit_code == 0, result.output
    summary = json.loads(result.stdout)
    assert summary["status"] == "needs_approval"
    plan = json.loads(out.read_bytes())
    assert plan["operation"] == "createFirewallPolicy"
    assert plan["expected"]["getNetworksOverviewPage"] == NETWORKS
    assert plan["expected"]["ruleClients"] == [
        {"id": PEER, "name": "Printer", "ipAddress": "192.168.2.120"}
    ]
    rule = plan["body"]
    assert rule["action"] == {"type": "ALLOW", "allowReturnTraffic": True}
    assert rule["loggingEnabled"] and rule["enabled"]
    assert rule["ipProtocolScope"] == {
        "ipVersion": "IPV4",
        "protocolFilter": {
            "type": "NAMED_PROTOCOL",
            "protocol": {"name": "tcp"},
            "matchOpposite": False,
        },
    }
    assert rule["source"]["zoneId"] == DMZ and rule["destination"]["zoneId"] == LAN
    assert rule["source"]["trafficFilter"]["ipAddressFilter"]["items"] == [
        {"type": "IP_ADDRESS", "value": "192.168.60.63"}
    ]
    assert rule["destination"]["trafficFilter"]["portFilter"]["items"] == [
        {"type": "PORT_NUMBER", "value": 631},
        {"type": "PORT_NUMBER_RANGE", "start": 8000, "stop": 8002},
    ]


def test_dry_run_explicit_zones_and_no_confirmation_bypass(state):
    args = [
        "api",
        "firewall",
        "add",
        "Deny",
        "--action",
        "drop",
        "--src-zone",
        "dmz",
        "--dst-zone",
        LAN,
        "--protocol",
        "tcp_udp",
        "--dst-port",
        "5353",
    ]
    result = runner.invoke(app, [*args, "--dry-run", "-o", "json"])
    assert result.exit_code == 0, result.output
    preview = json.loads(result.stdout)
    assert preview["status"] == "preview"
    assert preview["body"]["action"] == {"type": "BLOCK"}
    assert "getNetworksOverviewPage" not in preview["checked"]
    assert runner.invoke(app, [*args, "--yes"]).exit_code != 0
    assert runner.invoke(app, ["lo", *args[1:], "--yes"]).exit_code != 0


@pytest.mark.parametrize(
    ("args", "error"),
    [
        (["--src-zone", "external", "--dst-zone", "Internal"], "Unknown firewall zone"),
        (["--dst-port", "3850"], "Port filters require"),
        (["--src", "192.168.60.0/24"], "subnet"),
        (["--src", "10.99.99.99", "--dst", "192.168.2.120"], "Could not map src IP"),
        (["--src", "192.168.60.63", "--dst", "::1"], "IP family"),
        (["--protocol", "tcp", "--dst-port", ","], "Invalid dst port"),
    ],
)
def test_bad_policy_is_rejected(state, args, error):
    result = runner.invoke(app, ["lo", "firewall", "add", "Invalid", *args])
    assert result.exit_code == 1
    assert error in result.stderr


def test_move_preserves_both_sides_and_binds_the_zone_pair(state):
    result = runner.invoke(
        app,
        ["api", "firewall", "move", LAST, "--src-zone", DMZ, "--dst-zone", LAN, "--before", PEER],
    )
    assert result.exit_code == 0, result.output
    change = json.loads(result.stdout)
    assert change["parameters"] == {"sourceFirewallZoneId": DMZ, "destinationFirewallZoneId": LAN}
    assert change["previous"] == ORDER
    assert change["body"]["orderedFirewallPolicyIds"] == {
        "beforeSystemDefined": [POLICY, LAST, PEER],
        "afterSystemDefined": [],
    }
    with pytest.raises(NetworkError, match="exactly once"):
        plans.prepare(
            Network(),
            plans.FIREWALL_ORDER,
            change["parameters"],
            {
                "orderedFirewallPolicyIds": {
                    "beforeSystemDefined": [POLICY],
                    "afterSystemDefined": [],
                }
            },
        )


def test_disable_is_put_logging_is_patch_and_rollback_checks_live_result(state):
    result = runner.invoke(app, ["api", "firewall", "set", POLICY, "--disabled"])
    assert result.exit_code == 0, result.output
    change = json.loads(result.stdout)
    assert change["method"] == "PUT"
    assert change["body"] == {**plans.policy_body(RULE), "enabled": False}
    assert "index" not in change["body"] and "metadata" not in change["body"]
    assert "schedule" not in change["body"]
    result = runner.invoke(app, ["api", "firewall", "set", POLICY, "--logging"])
    assert result.exit_code == 0, result.output
    assert json.loads(result.stdout)["body"] == {"loggingEnabled": True}
    assert json.loads(result.stdout)["method"] == "PATCH"
    after = {**RULE, "enabled": False}
    receipt = {**change, "after": after, "status": "verified"}
    with pytest.raises(NetworkError, match="changed"):
        plans.rollback(Network(), receipt)
    state["getFirewallPolicies"] = [after]
    assert plans.rollback(Network(), receipt)["body"] == plans.policy_body(RULE)


def test_zone_and_existing_network_filters_include_names_in_review(state):
    state["getNetworksOverviewPage"] = [{"id": LAN, "name": "Office", "vlanId": 20}]
    state["getFirewallPolicies"][0]["source"]["trafficFilter"] = {
        "type": "NETWORK",
        "networkFilter": {"matchOpposite": False, "networkIds": [LAN]},
    }
    network = Network()
    for operation, params, body in [
        ("deleteFirewallPolicy", {"firewallPolicyId": POLICY}, None),
        ("patchFirewallPolicy", {"firewallPolicyId": POLICY}, {"loggingEnabled": True}),
        ("createFirewallZone", {}, {"name": "Print", "networkIds": [LAN]}),
    ]:
        plan = plans.prepare(network, operation, params, body)
        assert plan["expected"]["getNetworksOverviewPage"] == state["getNetworksOverviewPage"]
