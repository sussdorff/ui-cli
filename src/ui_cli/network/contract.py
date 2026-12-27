"""Discover and validate official operations without contacting a console."""

import json
import re
from functools import cache
from pathlib import Path
from typing import Any
from uuid import UUID

type Object = dict[str, Any]

MASK = "[redacted]"
PRIVATE_FIELDS = {"passphrase", "password", "personalwifipassword", "presharedkeys", "code"}


class NetworkError(Exception):
    """An error safe to report to the CLI caller."""


@cache
def catalog() -> Object:
    data: Object = json.loads(Path(__file__).with_name("contract.json").read_bytes())
    return data


def plan_bytes(plan: Object) -> bytes:
    """Use exactly these bytes for the plan file, preview hash and native review."""
    return json.dumps(plan, sort_keys=True, allow_nan=False, separators=(",", ":")).encode()


def present(value: Object) -> Object:
    """Drop nulls representing disabled optional features from UniFi detail responses."""

    def clean(item: Any) -> Any:
        if isinstance(item, dict):
            return present(item)
        if isinstance(item, list):
            return [clean(v) for v in item]
        return item

    return {k: clean(v) for k, v in value.items() if v is not None}


def describe(operation: str) -> Object:
    spec = catalog()["operations"].get(operation)
    if not isinstance(spec, dict):
        raise NetworkError("Unknown operation. Use 'ui api operations' to list operation IDs.")
    return spec


def body_schema(operation: str) -> Object:
    root = describe(operation).get("body", {})
    definitions = catalog()["$defs"]
    used: Object = {}

    def visit(value: Any) -> None:
        if isinstance(value, dict):
            if "$ref" in value:
                name = value["$ref"].split("/")[-1]
                if name not in used:
                    used[name] = definitions[name]
                    visit(used[name])
            else:
                for child in value.values():
                    visit(child)
        elif isinstance(value, list):
            for child in value:
                visit(child)

    visit(root)
    return {**root, "$defs": used}


def reject_masked_secrets(value: Any) -> None:
    """A redacted GET field is never a replacement credential in a PUT."""
    if isinstance(value, dict):
        for field, child in value.items():
            if field.lower() in PRIVATE_FIELDS and child == MASK:
                raise NetworkError("Cannot write a redaction placeholder as a credential.")
            reject_masked_secrets(child)
    elif isinstance(value, list):
        for child in value:
            reject_masked_secrets(child)


def validate_body(operation: str, body: Object | None) -> None:
    if "body" not in describe(operation):
        if body is not None:
            raise NetworkError("This operation takes no body.")
        return
    if not isinstance(body, dict) or not body:
        raise NetworkError("Supply a non-empty JSON object with --body FILE or --body -.")
    reject_masked_secrets(body)
    # Import the validator only for writes. Keep discovery and reads fast.
    from jsonschema import Draft202012Validator

    validator = Draft202012Validator(
        body_schema(operation), format_checker=Draft202012Validator.FORMAT_CHECKER
    )
    error = next(validator.iter_errors(body), None)
    if error:
        # Never echo the rejected instance. It may contain a WiFi password.
        where = ".".join(str(key) for key in error.absolute_path) or "body"
        if (
            error.validator == "required"
            and isinstance(error.validator_value, list)
            and isinstance(error.instance, dict)
        ):
            missing = set(error.validator_value) - error.instance.keys()
            reason = "missing " + ", ".join(sorted(missing))
        else:
            reason = f"violates {error.validator}"
        raise NetworkError(
            f"Invalid {operation} body at {where} ({reason}). See 'ui api describe'."
        )


def identifier(value: str) -> str:
    if isinstance(value, str) and re.fullmatch(r"[a-fA-F0-9-]{36}", value):
        try:
            if str(UUID(value)) == value.lower():
                return value.lower()
        except ValueError:
            pass
    raise NetworkError("Expected a UniFi UUID. Use getSiteOverviewPage for site IDs.")


def parameters(operation: str, raw: dict[str, str], site: str | None) -> dict[str, str]:
    """Accept only declared parameters. Site identity is bound separately in every plan."""
    spec = describe(operation)["parameters"]
    if not isinstance(raw, dict) or set(raw) - spec.keys() or "siteId" in raw:
        raise NetworkError("Unexpected parameter. Use --site for siteId and 'ui api describe'.")
    result: dict[str, str] = {}
    for key, definition in spec.items():
        value = site if key == "siteId" else raw.get(key)
        if value is None:
            if definition["required"]:
                raise NetworkError(f"Missing required parameter {key}.")
            continue
        if not isinstance(value, str) or not value.strip() or len(value) > 4096:
            raise NetworkError(f"Invalid value for {key}.")
        if definition.get("format") == "uuid":
            value = identifier(value)
        elif definition["type"] == "integer":
            minimum = definition.get("minimum", 0)
            maximum = definition.get("maximum", 2**31 - 1)
            if not re.fullmatch("[0-9]{1,10}", value) or not minimum <= int(value) <= maximum:
                raise NetworkError(f"{key} must be an integer in {minimum}..{maximum}.")
            value = str(int(value))
        elif definition["type"] == "boolean":
            if value not in ("true", "false"):
                raise NetworkError(f"{key} must be true or false.")
        if key != "siteId":
            result[key] = value
    return result


def read_request(
    operation: str,
    site: str | None,
    params: dict[str, str] | None = None,
    *,
    all_pages: bool = False,
    details: bool = False,
) -> Object:
    spec = describe(operation)
    if spec["method"] != "GET":
        raise NetworkError("Use 'ui api plan' to prepare a change.")
    args = parameters(operation, params or {}, site)
    if all_pages and ("offset" not in spec["parameters"] or "offset" in args or "limit" in args):
        raise NetworkError("--all requires a paginated operation without offset or limit.")
    if details and (operation != "getNetworksOverviewPage" or not all_pages):
        raise NetworkError("Network expansion requires a full network listing.")
    return {"operation": operation, "parameters": args, "all": all_pages, "details": details}
