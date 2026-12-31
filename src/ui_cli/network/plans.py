"""Short-lived, target-bound plans. A plan is an input to review, never a permission."""

import hashlib
import json
import time
from pathlib import Path
from typing import Any

from ui_cli.network import dhcp
from ui_cli.network.client import Network, native, origin, redact
from ui_cli.network.contract import (
    NetworkError,
    Object,
    catalog,
    describe,
    identifier,
    parameters,
    present,
    read_request,
    validate_body,
)
from ui_cli.network.contract import plan_bytes as plan_bytes

MAX_AGE = 600
FIREWALL_ORDER = "updateFirewallPolicyOrdering"


def snapshot(
    network: Network,
    operation: str,
    params: dict[str, str],
    *,
    networks: bool = False,
    hosts: tuple[str, ...] = (),
) -> Object:
    """Check all rules and zones together, including both halves of a zone-pair order."""
    spec = describe(operation)
    reads = []
    if "/firewall/" in spec["path"]:
        reads = [
            read_request(name, network.site, all_pages=True)
            for name in ("getFirewallPolicies", "getFirewallZones")
        ]
        if operation == FIREWALL_ORDER:
            reads.append(read_request("getFirewallPolicyOrdering", network.site, params))
        if hosts:
            reads.append(
                read_request("getConnectedClientOverviewPage", network.site, all_pages=True)
            )
        if networks:
            reads.append(
                read_request("getNetworksOverviewPage", network.site, all_pages=True, details=True)
            )
    elif spec["method"] in {"DELETE", "PUT", "PATCH"}:
        for name, candidate in catalog()["operations"].items():
            if (
                candidate["method"] == "GET"
                and candidate["path"] == spec["path"]
                and "offset" not in candidate["parameters"]
            ):
                shared = {k: v for k, v in params.items() if k in candidate["parameters"]}
                reads.append(read_request(name, network.site, shared))
                break
    if not reads:
        return {}
    values = network.batch(reads)
    state = {read["operation"]: value for read, value in zip(reads, values, strict=True)}
    if hosts:
        # Keep only the identities used in the dialog, never the full client list.
        state["ruleClients"] = [
            {field: row[field] for field in ("id", "name", "ipAddress") if field in row}
            for row in state.pop("getConnectedClientOverviewPage")
            if row.get("ipAddress") in hosts
        ]
    return state


def previous(operation: str, params: dict[str, str], expected: Object) -> Object | None:
    detail = {"updateNetwork": "getNetworkDetails", FIREWALL_ORDER: "getFirewallPolicyOrdering"}
    if operation in detail:
        return dict(expected[detail[operation]])
    for field, key in (
        ("firewallPolicyId", "getFirewallPolicies"),
        ("firewallZoneId", "getFirewallZones"),
    ):
        if field in params:
            matches: list[Object] = [item for item in expected[key] if item["id"] == params[field]]
            if len(matches) != 1:
                raise NetworkError(f"Unknown or ambiguous {field}.")
            return matches[0]
    return None


def policy_body(policy: Object) -> Object:
    """Drop response-only IDs, indices, metadata and unset optional fields."""
    return present({k: v for k, v in policy.items() if k not in {"id", "index", "metadata"}})


def validate_order(current: Object, body: Object) -> None:
    def ids(order: Object) -> list[str]:
        values = order["orderedFirewallPolicyIds"]
        return [*values["beforeSystemDefined"], *values["afterSystemDefined"]]

    old, new = ids(current), ids(body)
    if not old or len(new) != len(set(new)) or sorted(old) != sorted(new):
        raise NetworkError("Reordering must preserve every user policy ID exactly once.")


def prepare(
    network: Network,
    operation: str,
    params: dict[str, str],
    body: Object | None,
    *,
    expected: Object | None = None,
) -> Object:
    if describe(operation)["method"] == "GET":
        raise NetworkError("Use 'ui api get' for reads.")
    args = parameters(operation, params, network.site)
    validate_body(operation, body)
    if expected is None:
        expected = snapshot(network, operation, args)
    if operation == "updateNetwork" and body and "affectedClients" not in expected:
        dhcp.check_clients(network, expected, body)
    prior = previous(operation, args, expected)
    if (
        operation.endswith(("FirewallPolicy", "FirewallZone"))
        and "getNetworksOverviewPage" not in expected
    ):
        # A removal can refer to a network only in the old rule. Resolve both sides.
        sides = [obj for obj in (prior, body) if obj]
        if any(obj.get("networkIds") for obj in sides) or any(
            ((obj.get(side) or {}).get("trafficFilter") or {}).get("type") == "NETWORK"
            for obj in sides
            for side in ("source", "destination")
        ):
            op = "getNetworksOverviewPage"
            expected[op] = network.batch(
                [read_request(op, network.site, all_pages=True, details=True)]
            )[0]
    if operation == FIREWALL_ORDER and prior and body:
        validate_order(prior, body)
    return {
        "version": catalog()["version"],
        "createdAt": int(time.time()),
        "controller": network.controller,
        "siteId": network.site,
        "operation": operation,
        "parameters": args,
        "body": body,
        "expected": expected,
    }


def preview(plan: Object) -> Object:
    spec = describe(plan["operation"])
    result = {
        "status": "needs_approval",
        "sha256": hashlib.sha256(plan_bytes(plan)).hexdigest(),
        "method": spec["method"],
        "path": spec["path"],
        **{k: redact(v) for k, v in plan.items() if k != "expected"},
        "previous": previous(plan["operation"], plan["parameters"], plan["expected"]),
        "checked": list(plan["expected"]),
        "expiresAt": plan["createdAt"] + MAX_AGE,
    }
    if "affectedClients" in plan["expected"]:
        result["dhcpReview"] = dhcp.review(plan["expected"], plan["body"])
    return result


def apply(plan: Object) -> Object:
    if (
        set(plan)
        != {
            "version",
            "createdAt",
            "controller",
            "siteId",
            "operation",
            "parameters",
            "body",
            "expected",
        }
        or plan["version"] != catalog()["version"]
    ):
        raise NetworkError("Invalid or outdated plan. Create a fresh plan.")
    if type(plan["createdAt"]) is not int or not 0 <= time.time() - plan["createdAt"] < MAX_AGE:
        raise NetworkError("Plan expired or timestamp invalid. Create a fresh plan.")
    op = plan["operation"]
    if not isinstance(op, str) or describe(op)["method"] == "GET":
        raise NetworkError("Expected a change plan.")
    if not isinstance(plan["controller"], str) or origin(plan["controller"]) != plan["controller"]:
        raise NetworkError("Invalid controller.")
    if not isinstance(plan["expected"], dict):
        raise NetworkError("Invalid plan precondition.")
    parameters(op, plan["parameters"], identifier(plan["siteId"]))
    validate_body(op, plan["body"])
    # The helper independently resolves this typed request against its own enrolled target,
    # renders the change, requests Mac authentication and compares the live state before sending.
    return native("apply", plan)


def rollback(network: Network, receipt: Object) -> Object:
    """Generate an inverse for a verified change, guarded by its observed result."""
    if (
        receipt.get("status") != "verified"
        or receipt.get("controller") != network.controller
        or receipt.get("siteId") != network.site
        or not network.site
    ):
        raise NetworkError("Expected a verified receipt for this controller and site.")
    op = receipt["operation"]
    params = receipt["parameters"]
    prior, after = receipt["previous"], receipt["after"]
    state = snapshot(network, op, params)
    inverse: str
    body: Object | None
    if op == "updateNetwork":
        if state["getNetworkDetails"] != after:
            raise NetworkError("Network changed since the approved operation.")
        inverse, body = op, dhcp.network_body(prior)
    elif op == FIREWALL_ORDER:
        inverse, body = op, prior
        if state["getFirewallPolicyOrdering"] != after:
            raise NetworkError("Order changed since the approved operation.")
    elif op.endswith(("FirewallPolicy", "FirewallZone")):
        is_zone = op.endswith("Zone")
        kind = "FirewallZone" if is_zone else "FirewallPolicy"
        key = "firewallZoneId" if is_zone else "firewallPolicyId"
        items = state["getFirewallZones" if is_zone else "getFirewallPolicies"]
        target = (after or prior)["id"]
        matches = [item for item in items if item["id"] == target]
        if matches != ([after] if after else []):
            raise NetworkError("The target has changed since the approved operation.")
        params = {key: target}
        if op == "create" + kind:
            inverse, body = "delete" + kind, None
        elif op == "patchFirewallPolicy":
            inverse = op
            body = {k: prior[k] for k in receipt["changedFields"]}
        else:
            if op == "delete" + kind:
                inverse, params = "create" + kind, {}
            elif op == "update" + kind:
                inverse = op
            else:
                raise NetworkError("Unsupported firewall receipt.")
            body = (
                {"name": prior["name"], "networkIds": prior["networkIds"]}
                if is_zone
                else policy_body(prior)
            )
    else:
        raise NetworkError("Only verified firewall and network updates support rollback.")
    return prepare(network, inverse, params, body, expected=state)


def load_json(path: Path) -> Object:
    import sys

    def unique(pairs: list[tuple[str, Any]]) -> Object:
        obj = dict(pairs)
        if len(obj) != len(pairs):
            raise NetworkError("Duplicate JSON fields.")
        return obj

    try:
        if str(path) == "-":
            data = sys.stdin.buffer.read(8_388_609)
        else:
            with path.open("rb") as stream:
                data = stream.read(8_388_609)
        if len(data) > 8_388_608:
            raise NetworkError("JSON input exceeds 8 MiB.")
        value = json.loads(data, object_pairs_hook=unique)
        if not isinstance(value, dict):
            raise ValueError
        plan_bytes(value)  # Reject NaN and infinity.
        return value
    except ValueError, RecursionError:
        raise NetworkError("Expected a UTF-8 JSON object.") from None
