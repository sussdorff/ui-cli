"""Contract discovery, GET isolation and native approval boundaries."""

import json
import os
import re
from pathlib import Path
from unittest.mock import Mock

import httpx
import pytest
from jsonschema import Draft202012Validator
from typer.testing import CliRunner

from ui_cli import config
from ui_cli.commands import api
from ui_cli.main import app
from ui_cli.network import client, plans
from ui_cli.network.contract import (
    NetworkError,
    body_schema,
    catalog,
    parameters,
    validate_body,
)

runner = CliRunner()
SITE = "12345678-0000-4000-8000-000000000001"
ZONE = "12345678-0000-4000-8000-000000000002"


@pytest.fixture
def settings(monkeypatch):
    s = config.settings
    monkeypatch.setattr(s, "network_site_id", SITE)
    monkeypatch.setattr(s, "controller_url", "https://gateway.test")
    monkeypatch.setattr(s, "network_read_key", "only-for-read-tests")
    return s


def test_native_command_allowlist_matches_all_official_operations():
    root = Path(client.__file__).parents[1]
    swift = (root / "approval/Sources/UniFiApproval/Operations.swift").read_text()
    routes = re.findall(r'"(\w+)": Route\("(\w+)", "([^"]+)", "([^"]*)", (true|false)\)', swift)
    specs = catalog()["operations"]
    assert f'let apiVersion = "{catalog()["version"]}"' in swift
    assert len(routes) == len(specs) == 79
    for name, method, path, query, body in routes:
        spec = specs[name]
        assert spec["method"] == method and spec["path"] == path
        assert set(query.split()) == {
            k + ("!" if v["required"] else "")
            for k, v in spec["parameters"].items()
            if "{" + k + "}" not in path
        }
        assert ("body" in spec) == (body == "true")
        if "body" in spec:
            Draft202012Validator.check_schema(body_schema(name))


def test_discovery_and_invalid_body_are_offline_and_do_not_leak_input(monkeypatch):
    monkeypatch.setattr(client, "native", Mock(side_effect=AssertionError))
    result = runner.invoke(app, ["api", "operations", "--group", "firewall"])
    assert len(json.loads(result.stdout)["operations"]) == 13
    result = runner.invoke(app, ["api", "describe", "updateFirewallPolicyOrdering"])
    details = json.loads(result.stdout)
    assert details["parameters"]["destinationFirewallZoneId"]["required"]
    assert "Ordered firewall policy IDs" in details["body"]["$defs"]
    result = runner.invoke(
        app,
        ["api", "plan", "createFirewallPolicy", "--body", "-"],
        input='{"passphrase":"should-not-appear"}',
    )
    assert result.exit_code == 1 and not result.stdout
    assert "should-not-appear" not in result.stderr
    assert "Invalid createFirewallPolicy" in result.stderr
    result = runner.invoke(app, ["api", "get", "deleteNetwork"])
    assert result.exit_code == 1 and "changes state" in result.stderr


def test_secure_get_pagination_and_redaction(settings, monkeypatch):
    calls = []
    real_client = httpx.Client

    def respond(request):
        calls.append(request)
        assert request.method == "GET" and request.headers["x-api-key"] == settings.network_read_key
        assert request.url.path == f"/proxy/network/integration/v1/sites/{SITE}/wifi/broadcasts"
        offset = int(request.url.params["offset"])
        assert request.url.params["filter"] == "name.eq('staff+')"
        return httpx.Response(
            200,
            json={
                "data": [{"name": offset, "passphrase": "test-secret"}],
                "count": 1,
                "offset": offset,
                "totalCount": 2,
            },
        )

    def build(**kwargs):
        assert not kwargs["trust_env"] and not kwargs["follow_redirects"]
        assert kwargs["verify"].check_hostname
        return real_client(transport=httpx.MockTransport(respond), **kwargs)

    monkeypatch.setattr(httpx, "Client", build)
    result = runner.invoke(
        app, ["api", "get", "getWifiBroadcastPage", "--all", "-p", "filter=name.eq('staff+')"]
    )
    assert result.exit_code == 0, result.output
    assert len(calls) == 2
    assert [row["name"] for row in json.loads(result.stdout)] == [0, 1]
    assert "test-secret" not in result.output


def test_masked_credentials_cannot_be_submitted_as_new_passwords(settings, monkeypatch):
    body = {
        "type": "IOT_OPTIMIZED",
        "name": "Office",
        "enabled": True,
        "hideName": False,
        "channel2gLockedTo6": False,
        "clientIsolationEnabled": False,
        "dtimPeriod2gLockedTo3": False,
        "multicastToUnicastConversionEnabled": False,
        "uapsdEnabled": False,
        "securityConfiguration": {"type": "WPA2_PERSONAL", "passphrase": "test-password"},
    }
    operation = "updateWifiBroadcast"
    validate_body(operation, body)
    masked = client.redact(body)
    network = client.Network()
    monkeypatch.setattr(network, "batch", Mock(side_effect=AssertionError))
    with pytest.raises(NetworkError, match="redaction placeholder"):
        plans.prepare(network, operation, {"wifiBroadcastId": ZONE}, masked)
    with pytest.raises(NetworkError, match="redaction placeholder"):
        validate_body(operation, {"securityConfiguration": {"presharedKeys": [masked]}})
    assert client.redact({"code": "DE"}, operation="getCountries") == {"code": "DE"}
    assert client.redact({"code": "test-voucher"}, operation="getVoucher") == {"code": "[redacted]"}


@pytest.mark.parametrize(
    "endpoint",
    [
        "http://gateway.test",
        "https://user@gateway.test",
        "https://gateway.test/api",
        "https://gateway.test?x=1",
    ],
)
def test_require_plain_https_origin(endpoint):
    with pytest.raises(NetworkError):
        client.origin(endpoint)


def test_refuse_arbitrary_params_and_invalid_discriminators():
    for args in ({"siteId": SITE}, {"path": "networks"}, {"offset": "-1"}, {"limit": "201"}):
        with pytest.raises(NetworkError):
            parameters("getFirewallPolicies", args, SITE)
    with pytest.raises(NetworkError):
        parameters("getFirewallPolicyOrdering", {"sourceFirewallZoneId": ZONE}, SITE)
    with pytest.raises(NetworkError):
        validate_body("patchFirewallPolicy", {"enabled": False})
    with pytest.raises(NetworkError):
        validate_body(
            "createFirewallPolicy",
            {
                "name": "Rule",
                "action": {"type": "ALLOW"},
                "enabled": True,
                "source": {"zoneId": ZONE},
                "destination": {"zoneId": ZONE},
                "loggingEnabled": False,
                "ipProtocolScope": {"ipVersion": "IPV4"},
            },
        )


def test_legacy_credentials_never_used_for_new_reads_or_writes(settings, monkeypatch):
    monkeypatch.setattr(settings, "network_read_key", "")
    monkeypatch.setattr(settings, "controller_api_key", "legacy")
    monkeypatch.setattr(settings, "controller_password", "legacy")
    native = Mock(
        side_effect=[
            {"enrolled": True, "controller": settings.controller_url, "siteId": SITE},
            {"results": [{"applicationVersion": "11.1.65"}]},
        ]
    )
    monkeypatch.setattr(client, "native", native)
    assert client.Network().get("getInfo") == {"applicationVersion": "11.1.65"}
    assert "legacy" not in str(native.call_args_list)
    assert [c.args[0] for c in native.call_args_list] == ["status", "read"]


def test_local_approval_test_never_reads_configuration_or_takes_a_secret(settings, monkeypatch):
    helper = Mock(return_value={"status": "verified", "controllerAccess": False})
    monkeypatch.setattr(api, "native", helper)
    result = runner.invoke(app, ["api", "test-approval"])
    assert result.exit_code == 0
    assert json.loads(result.stdout)["controllerAccess"] is False
    helper.assert_called_once_with("test-approval", {})
    assert runner.invoke(app, ["api", "test-approval", "--controller", "test"]).exit_code != 0
    assert runner.invoke(app, ["api", "enroll", "--key", "invalid"]).exit_code != 0
    assert runner.invoke(app, ["api", "enroll"]).exit_code != 0
    assert helper.call_count == 1
    assert runner.invoke(app, ["api", "enroll", "--key-stdin"]).exit_code == 0
    helper.assert_called_with(
        "enroll", {"controller": settings.controller_url, "siteId": SITE, "certificateSHA256": None}
    )


def test_helper_does_not_inherit_vault_access_and_old_build_is_detected(monkeypatch, tmp_path):
    path = tmp_path / "fake"
    path.touch()
    monkeypatch.setattr(client, "helper_path", lambda: path)
    monkeypatch.setattr(client.sys, "platform", "darwin")
    monkeypatch.setenv("OP_SERVICE_ACCOUNT_TOKEN", "test-only")
    monkeypatch.setenv("UNIFI_NETWORK_READ_KEY", "test-only")
    previous = {"approvalPolicy": "deviceOwnerAuthentication", "enrollmentInput": "key-stdin"}
    run = Mock(return_value=Mock(returncode=0, stdout=json.dumps(previous).encode()))
    monkeypatch.setattr(client.subprocess, "run", run)
    status = client.native("status", {})
    assert status["helperUpdateRequired"] is True
    assert status["approvalReady"] is False
    assert run.call_args.args[0] == [path, "status"]
    assert set(run.call_args.kwargs["env"]) == {"HOME", "PATH"}
    assert run.call_args.kwargs["input"] == b"{}"


def test_legacy_enrollment_prompts_for_a_new_owner_approval(settings, monkeypatch):
    monkeypatch.setattr(settings, "network_read_key", "")
    helper = Mock(
        return_value={"reenrollmentRequired": True, "enrollmentHint": "Run ui api enroll again."}
    )
    monkeypatch.setattr(client, "native", helper)
    with pytest.raises(NetworkError, match="enroll again"):
        client.Network()
    helper.assert_called_once_with("status", {})


def test_enrollment_passes_only_a_private_descriptor_and_refuses_a_terminal(monkeypatch, tmp_path):
    helper = tmp_path / "fake"
    helper.touch()
    monkeypatch.setattr(client, "helper_path", lambda: helper)
    monkeypatch.setattr(client.sys, "platform", "darwin")
    key = tmp_path / "fixture"
    key.write_bytes(b"synthetic-private-value")
    message = {"controller": "https://gateway.test"}
    descriptors = []

    def run(args, **kwargs):
        (fd,) = kwargs["pass_fds"]
        descriptors.append(fd)
        assert args == [helper, "enroll", str(fd)]
        assert json.loads(kwargs["input"]) == message
        assert "synthetic-private-value" not in repr((args, kwargs))
        assert os.read(fd, 100) == b"synthetic-private-value"
        return Mock(returncode=0, stdout=b'{"enrolled":true}')

    monkeypatch.setattr(client.subprocess, "run", run)
    with key.open() as stream:
        monkeypatch.setattr(client.sys, "stdin", stream)
        assert client.native("enroll", message) == {"enrolled": True}
        assert not stream.closed
        with pytest.raises(OSError):
            os.fstat(descriptors[0])
    monkeypatch.setattr(client.sys, "stdin", Mock(isatty=lambda: True))
    with pytest.raises(NetworkError, match="Redirect"):
        client.native("enroll", message)
    assert len(descriptors) == 1


def test_unexpected_helper_exit_never_echoes_credentials_or_implies_a_retry(monkeypatch, tmp_path):
    path = tmp_path / "fake"
    path.touch()
    monkeypatch.setattr(client, "helper_path", lambda: path)
    monkeypatch.setattr(client.sys, "platform", "darwin")
    run = Mock(
        side_effect=[
            Mock(returncode=0, stdout=b"", stderr=b"sensitive diagnostic"),
            Mock(returncode=1, stdout=b"sensitive text", stderr=b"sensitive diagnostic"),
        ]
    )
    monkeypatch.setattr(client.subprocess, "run", run)
    with path.open() as stream:
        monkeypatch.setattr(client.sys, "stdin", stream)
        with pytest.raises(NetworkError, match=r"no reply .*ui api status") as empty:
            client.native("enroll", {})
    with pytest.raises(NetworkError, match=r"invalid reply .*may have been sent") as malformed:
        client.native("apply", {})
    assert "sensitive" not in str(empty.value) + str(malformed.value)
    assert run.call_count == 2


def test_apply_is_native_only_and_never_uses_the_python_key(settings, monkeypatch, tmp_path):
    path = tmp_path / "device.plan.json"
    plan = plans.prepare(
        client.Network(), "executeAdoptedDeviceAction", {"deviceId": ZONE}, {"action": "RESTART"}
    )
    path.write_text(json.dumps(plan))
    native = Mock(return_value={"status": "acknowledged"})
    monkeypatch.setattr(plans, "native", native)
    result = runner.invoke(app, ["api", "apply", str(path)])
    assert result.exit_code == 0, result.output
    native.assert_called_once_with("apply", plan)
    assert settings.network_read_key not in str(native.call_args)
    receipt = Path(json.loads(result.stdout)["receipt"])
    assert receipt.stat().st_mode & 0o777 == 0o600
    assert runner.invoke(app, ["api", "apply", str(path)]).exit_code == 1
    assert native.call_count == 1
    for invalid in ({"createdAt": 0}, {"path": "/test"}, {"version": "older"}):
        with pytest.raises(NetworkError):
            plans.apply({**plan, **invalid})
    assert native.call_count == 1


def test_declined_approval_leaves_no_receipt_and_unknown_result_is_nonzero(
    settings, monkeypatch, tmp_path
):
    path = tmp_path / "device.plan.json"
    plan = plans.prepare(
        client.Network(), "executeAdoptedDeviceAction", {"deviceId": ZONE}, {"action": "RESTART"}
    )
    path.write_text(json.dumps(plan))
    native = Mock(side_effect=[NetworkError("Mac approval cancelled"), {"status": "unknown"}])
    monkeypatch.setattr(plans, "native", native)
    reply = runner.invoke(app, ["api", "apply", str(path)])
    assert reply.exit_code == 1 and "cancelled" in reply.stderr
    assert not list(tmp_path.glob("*.receipt.json"))
    reply = runner.invoke(app, ["api", "apply", str(path)])
    assert reply.exit_code == 2
    assert json.loads(reply.stdout)["status"] == "unknown"
    assert native.call_count == 2


def test_session_uses_one_private_socket_and_never_promotes_writes(monkeypatch, tmp_path):
    import socket
    import threading

    # Use a short relative address even under long macOS temporary paths.
    monkeypatch.chdir(tmp_path)
    helper = Path("helper")
    helper.touch()
    monkeypatch.setattr(client, "helper_path", lambda: helper)
    monkeypatch.setattr(client.sys, "platform", "darwin")
    seen = []

    def serve(listener):
        with listener:
            for answer in ({"results": [1]}, {"readSessionSeconds": 90}, {"locked": True}):
                with listener.accept()[0] as peer, peer.makefile("rb") as stream:
                    seen.append(json.load(stream))
                    peer.sendall(json.dumps(answer).encode())

    def launch(args, **options):
        assert args == [helper, "read-session"]
        assert set(options["env"]) == {"HOME", "PATH"}
        assert options["stdin"].family == socket.AF_UNIX
        assert Path("reads-v2.sock").stat().st_mode & 0o777 == 0o600
        threading.Thread(target=serve, args=(options["stdin"].dup(),), daemon=True).start()

    start = Mock(side_effect=launch)
    monkeypatch.setattr(client.subprocess, "Popen", start)
    assert client.native("lock", {}) == {"locked": True}
    start.assert_not_called()
    assert client.native("read", {"requests": []}) == {"results": [1]}
    assert client._session("status", {}) == {"readSessionSeconds": 90}
    assert client.native("lock", {}) == {"locked": True}
    assert [item["action"] for item in seen] == ["read", "status", "lock"]
    start.assert_called_once()
    run = Mock(return_value=Mock(returncode=0, stdout=b'{"status":"verified"}'))
    monkeypatch.setattr(client.subprocess, "run", run)
    client.native("apply", {})
    assert run.call_args.args[0] == [helper, "apply-reviewed"]
