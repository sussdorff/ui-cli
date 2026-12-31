# Official Network API and macOS approval

Use **ui api** to work with the local [UniFi Network Integration API](https://developer.ui.com/network/v11.1.65/gettingstarted).
The bundled [11.1.65 contract](https://developer.ui.com/network/v11.1.65/openapi.json)
covers 43 reads and 36 changes. Firmware, enabled features and permissions determine
what a particular console accepts. This interface works directly over HTTPS.

## Set up the Mac once

Use macOS 14 or newer, a Secure Enclave, a Mac login password and Xcode
Command Line Tools. An unlocked Mac on an external display can stay closed.
Install ui-cli from the checkout or wheel and run the following locally.

```bash
ui api install-helper
ui api status
ui api test-approval
```

Look for **approvalReady** in the status output. **touchID** can be false
while approval works. **test-approval** asks macOS to authenticate you,
then protects and opens a random value using the same Secure Enclave policy
as enrollment. It never uses the saved credential or contacts a controller.
The [macOS system dialog](https://developer.apple.com/documentation/localauthentication/lapolicy/deviceownerauthentication)
supports your Mac login password. macOS can also offer Touch ID or a paired
Apple Watch when available. Enter your Mac password only in the system dialog.

The installer builds the included Swift sources and ad-hoc signs the local
executable with the hardened runtime. A process using your Mac account can
replace a local build or its sources. Install and rebuild the helper yourself
from a reviewed checkout or wheel. Check that the helper and catalog versions
agree after an upgrade. Allow a new Keychain access prompt only when you
expect it after your own installation. Cancel unexpected authentication prompts.

### Enroll from 1Password or a private input card

1. Save a local integration key from [Network > Integrations](https://help.ui.com/hc/en-us/articles/30076656117655-Getting-Started-with-the-Official-UniFi-API)
   in a 1Password vault that the agent and its service account cannot read.
2. In T3 Code, use a private secret card with separate fields for the HTTPS
   origin and the local API key. Fill the key from 1Password. No username,
   controller password or Mac password goes in the card. The agent redirects
   the card's key file into the command below. Outside T3 Code, use a trusted
   secret provider's pipe or private temporary file.
3. Check the console, site and TLS information in the macOS confirmation.
   If the key has access to several sites, pass **--site UUID**. The helper
   checks site access and reads the Network version before saving the key.
   Check **enrolled** in **ui api status** after setup.

```bash
ui api enroll --controller https://gateway.example --key-stdin < "$KEY_FILE"
```

**KEY_FILE** holds a path only. The helper reads one line from the redirected
descriptor. It rejects terminal input. The Python CLI never reads the key or
puts it in an argument, environment variable or JSON message. Private card
files can be read by processes running as your Mac user until removed. Use a
trusted enrollment session and remove the temporary files promptly. Use an
owner-controlled pipe outside the agent session for stronger separation.

The helper never calls **op**. A [1Password CLI session](https://developer.1password.com/docs/cli/app-integration-security/)
can authorize multiple commands. The helper requests a new Mac approval for
each change, even if the vault is unlocked.

For a private certificate, trust the issuing CA on the Mac or use
add **--certificate-sha256 HEX** to the enrollment command with the
independently verified SHA-256 digest of the leaf DER certificate.
The pin replaces system trust for this exact enrollment. Re-enroll after a
certificate change. Neither transport follows redirects or uses the legacy
TLS verification switch.

The supplied helper keeps the enrolled key out of Python. It stores an encrypted
envelope in the login Keychain. CryptoKit binds it to the controller, site and
certificate setting. Secure Enclave key use requires user presence. The helper
does not sync changes from 1Password. After rotating the key, enroll the new
one, check access and revoke the old key on the console.

**Upgrading a Touch ID-only installation** requires a new enrollment.
If **helperUpdateRequired** is true, rebuild with **ui api install-helper**.
If **reenrollmentRequired** is true, repeat the enrollment command. The old
envelope remains until the new credential has passed verification.

### Approve reads and lock the session

Update the CLI and run **ui api install-helper** together. The new helper
accepts the existing password-capable enrollment. No key rotation is needed.
Read **ui api status** for **reviewVersion** (2) and **readSessionSeconds**.
Zero means there is no active read authorization.

1. Check the controller, site, requested data, filters and page scope. One
   decision covers the listed batch, including any indicated detail lookups.
   **Ablehnen** cancels. **Einmal lesen** approves that batch only.
2. On the first approved read, macOS requests authentication. The local
   helper retains the authentication context in memory for up to ten minutes
   from authentication. Further reads still require a click. They never
   extend the deadline. The helper opens the encrypted key for each read.
   macOS can require fresh authentication sooner. If that happens, start
   another review.
3. Choose **Sitzung sperren** in a subsequent read window or run **ui api
   lock** to stop the session. Locking the desktop, switching users or
   sleeping also ends it. A concurrent read during review is refused.
   After an interruption, check the session status before requesting data.

A native button cannot prove human presence if another app can operate the
desktop through Accessibility. Keep desktop automation permissions away
from untrusted tools. Each write and enrollment still requires fresh macOS
authentication. The read session only sends GET requests. It uses the same
enrolled key as writes, so this restriction is enforced by the helper.

### Optional unattended reads

The optional read key bypasses the session and its per-batch dialog. To let an
agent inspect the site independently, configure the following **only if you
have independently verified read-only permission on the console**.

| Variable | Value |
|---|---|
| UNIFI_CONTROLLER_URL | HTTPS origin of the same console |
| UNIFI_NETWORK_SITE_ID | Site UUID |
| UNIFI_NETWORK_READ_KEY | Separate, restricted integration key |
| UNIFI_NETWORK_CA_FILE | Optional path to a PEM CA bundle for Python reads |

The read transport issues only GET. Anyone who can access that environment can
also use the key outside ui-cli. Never put an administrator key, reusable login,
session cookie or the enrolled write key in an agent's environment or files.
Keep older **lo** and cloud credentials out of the agent account. Legacy commands
that still use those separate credentials remain outside this approval boundary.

## Discover operations and read data

All successful **ui api** commands print JSON. The first two commands work
offline. Use the operation ID as printed, repeat **--param name=value** for
path and query parameters, and supply **--site UUID** separately when needed.

```bash
ui api operations --group firewall
ui api describe updateFirewallPolicyOrdering
ui api get getSiteOverviewPage --all
ui api get getConnectedClientOverviewPage --all
ui api get getFirewallPolicy --param firewallPolicyId="$POLICY_ID"
ui api firewall snapshot --out "$HOME/firewall-snapshot.json"
```

**--all** returns an array from all pages. Without it, the response retains
UniFi's page envelope. Known password and voucher fields are redacted. Both
the CLI and helper reject a masked credential in a request body. A
**[redacted]** value cannot preserve a WiFi password during a PUT. A
firewall snapshot contains zone policies, zones and traffic matching lists.
Keep a separate restorable console backup. Protect snapshots,
plans and receipts as sensitive local files. Plans include the request body
and relevant previous state, which may contain private configuration.

## Review a firewall change

The following example previews an inter-zone rule. Replace the test addresses
with the intended hosts. If address-based zone resolution is ambiguous, specify
both zones by exact name or UUID with **--src-zone** and **--dst-zone**.

```bash
ui api firewall add "Print service" --src 192.0.2.10 --dst 198.51.100.40 \
  --protocol tcp --dst-port 631 --out "$HOME/print.plan.json"
ui api apply "$HOME/print.plan.json"
```

The CLI keeps machine-readable JSON output. In the native **Übersicht** tab,
check the controller, site, source, destination, ports, protocol, exclusions,
action and enabled state. Updates show old and new values. The configured
action alone does not determine reachability because rule order matters.
**Technische Details** shows the exact request, prior state and review ID.
Network filters and zone membership require a unique name for every
referenced network. Planning can ask for an additional read to resolve
these names. The helper checks the snapshot again before writing.
For a reorder, compare the numbered lists labelled **bisher** and **neu**
on each side of the system rules. If a material selector cannot be
described safely, the helper refuses the write. Use the UniFi console to inspect unsupported rules.

For an address-based **firewall add**, the read batch includes connected
clients. Only matching IDs, names and IP addresses enter the saved plan.
A unique name helps identify the current device. The IP remains the rule
target. Before sending, the helper compares those identities and the
firewall snapshot with the controller and stops if they changed.

The preview includes a SHA-256 fingerprint. Compare its prefix with the
native review. A saved plan reports **needs_approval**.
Cancelling either the review or system authentication stops the
write. An approval authorizes one request. It cannot authorize a second change.
Plans expire after ten minutes. Create a fresh plan if the previous state has
changed.

To change an existing policy or its position, use a separate plan per change.

```bash
ui api firewall set "$POLICY_ID" --disabled --out "$HOME/disable.plan.json"
ui api firewall move "$POLICY_ID" --src-zone "$SOURCE_ZONE_ID" \
  --dst-zone "$DEST_ZONE_ID" --before "$PEER_ID" --out "$HOME/move.plan.json"
ui api firewall delete "$POLICY_ID" --out "$HOME/delete.plan.json"
```

Moving a policy requires the source and destination zone UUIDs. The plan
preserves the full ordered lists on both sides of the built-in policies.
Inspect the final order after adding a rule. New rules and reordering are
separate API operations.

## Check DHCP leases

    ui api dhcp leases --vlan 60

This read requires the enrolled Mac helper and one macOS approval. Rebuild
an older helper with **ui api install-helper**. The official API identifies
the enrolled site, VLAN subnet and connected clients. One additional
[internal GET for active leases](https://pkg.go.dev/github.com/unpoller/unifi/v5#Unifi.GetActiveDHCPLeases)
reads the site's snapshot. The helper filters IPv4 addresses to the selected
subnet, including addresses outside today's pool. The report omits MAC
addresses and hostnames. The internal endpoint is separate from the official
catalog. It never uses the unattended read key or a browser login.

**leases** includes entries even for disconnected devices. **assignment**
is **reserved** or **dynamic** only when UniFi supplies a reservation flag.
Otherwise it is **unknown**. **expiresAt**, when present, is Unix time in
seconds. **connectedWithoutLease** lists IP addresses absent from that
snapshot. Absence alone cannot establish that an address is static.
Access errors and unrecognized replies fail the check. If the controller
does not support this call, check IP Leases in the console.

## Change a DHCP pool

```bash
ui api dhcp --vlan 60 --start .100 --stop .254 --out "$HOME/pool.plan.json"
```

The preview derives the subnet from the live network and compares the old
and proposed pools. Last-octet shorthand requires a /24. Other networks
require full IPv4 addresses. For a pool starting at .6 and ending at .254,
this change removes .6 through .99 and leaves 155 addresses.

**Check IP Leases before approving.** The official connected-client API
does not identify the assignment method or enumerate offline leases.
The report lists connected clients with addresses entering or leaving the pool.
A device may have a static address, a reservation or a dynamic lease. Check
[UniFi's DHCP configuration](https://help.ui.com/hc/en-us/articles/360012097513-UniFi-DHCP-Server)
and the console's IP Leases view for outstanding allocations. A pool change
alone cannot immediately release an existing lease. The helper reads the
network and affected clients again before sending the change.

## Other operations and recovery

For other writes, inspect the schema first. The body must be a JSON object in
a local file or on stdin. The command accepts no arbitrary HTTP path or URL.

```bash
ui api describe updateDnsPolicy
ui api plan updateDnsPolicy -p dnsPolicyId="$POLICY_ID" --body policy.json \
  --out "$HOME/dns.plan.json"
```

Omit **--out** for preview only. New files are created with owner-only
permissions and existing files are never overwritten. The default receipt path
is the plan path plus **.receipt.json**. Check **status** before taking another action.

| Status | Meaning |
|---|---|
| verified | The helper read back a firewall or network update and checked the result. |
| acknowledged | Another operation returned HTTP success. Inspect its effect separately. |
| unknown or unverified | Exit 2. Inspect the console first. A write may have succeeded. |

Validation failures and cancelled reviews return nonzero. Transport failures
after dispatch never cause an application-level retry. A concurrent change
between the final GET and the write remains possible. Inspect the receipt.
The helper performs no background reversal.

Plan an inverse of a verified change, then review and authorize it separately.

```bash
ui api rollback "$HOME/pool.plan.json.receipt.json" --out "$HOME/restore.plan.json"
ui api apply "$HOME/restore.plan.json"
```

Rollback supports verified firewall operations and network updates when the
observed result still matches. Re-creating a deleted rule or zone assigns a
new ID. Review references and ordering separately. A rollback requires continued
access to the controller. Maintain a recovery path before changing management
access.

## Maintain the catalog

Download the official versioned OpenAPI document and run
**uv run tools/network_contract.py /path/to/openapi.json** from the source
checkout. Review the generated request schemas, version, source digest and
Swift route table together. Run the Python unit suite and **swift test
--package-path src/ui_cli/approval**. No live console is required for these tests.
