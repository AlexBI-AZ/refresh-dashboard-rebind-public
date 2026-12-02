"""Publish a prepared PBIP copy to a Fabric workspace with fabric-cicd.

runtime/Invoke-DeployRun.ps1 starts this script with the panel's Python. It reads one JSON
object from standard input:

    {"repositoryDirectory": "...", "workspaceId": "...", "itemTypes": ["SemanticModel", "Report"],
     "checkOnly": false, "token": "...", "expiresOn": 1700000000}

The token is a Fabric API access token from the panel's own sign-in; it is never printed or
written to disk. Log lines go to standard output. The last line is
"FABRIC_DEPLOY_RESULT {json}" with ok, items and error.

checkOnly reads the target workspace and the copied items the way fabric-cicd does before
publishing, and publishes nothing. A full run publishes with workspace folder publishing
turned off, so existing items stay in their folders, and never removes anything.
"""

import json
import sys
import time

RESULT_PREFIX = "FABRIC_DEPLOY_RESULT "
ALLOWED_TYPES = ("SemanticModel", "Report")


class StaticTokenCredential:
    """A TokenCredential that hands out the token the panel already obtained.

    fabric-cicd retries a request that failed with an expired token without limit, asking
    the credential again each time. Once the token has expired this credential refuses,
    so the run stops with a clear error instead of looping.
    """

    def __init__(self, token, expires_on):
        self._token = token
        self._expires_on = int(expires_on)

    def get_token(self, *scopes, **kwargs):
        from azure.core.credentials import AccessToken
        from azure.core.exceptions import ClientAuthenticationError

        if time.time() >= self._expires_on:
            raise ClientAuthenticationError(
                message="The Fabric token from the Control Panel has expired. Sign in again and start the deployment again."
            )
        return AccessToken(self._token, self._expires_on)


def emit_result(ok, items=None, error=""):
    print(RESULT_PREFIX + json.dumps({"ok": ok, "items": items or [], "error": error}), flush=True)


def read_config(stream):
    raw = stream.read()
    if isinstance(raw, bytes):
        # utf-8-sig: .NET prepends a byte order mark to stdin when the console runs in UTF-8.
        raw = raw.decode("utf-8-sig")
    config = json.loads(raw)
    if not isinstance(config, dict):
        raise ValueError("The deploy settings must be a JSON object.")
    for key in ("repositoryDirectory", "workspaceId", "token"):
        if not config.get(key):
            raise ValueError(f"The deploy settings have no {key}.")
    types = config.get("itemTypes") or []
    if not types or any(item_type not in ALLOWED_TYPES for item_type in types):
        raise ValueError("itemTypes must list SemanticModel and/or Report.")
    return config


def describe_items(workspace, item_types):
    items = []
    for item_type in item_types:
        for name, item in sorted(workspace.repository_items.get(item_type, {}).items()):
            items.append({"type": item_type, "name": name, "id": item.guid or ""})
    return items


def run(config, fabric_cicd):
    fabric_cicd.disable_file_logging()
    fabric_cicd.append_feature_flag("disable_workspace_folder_publish")
    credential = StaticTokenCredential(config["token"], config.get("expiresOn") or 0)
    config["token"] = None
    item_types = list(config["itemTypes"])
    workspace = fabric_cicd.FabricWorkspace(
        workspace_id=config["workspaceId"],
        repository_directory=config["repositoryDirectory"],
        item_type_in_scope=item_types,
        token_credential=credential,
        # The panel replaces the reviewed IDs in the copy itself; no parameter.yml is used.
        skip_parameterization=True,
    )
    if config.get("checkOnly"):
        # The same reads publish_all_items starts with: the target's items, then the copy.
        workspace._refresh_deployed_items()
        workspace._refresh_repository_items()
        items = []
        for entry in describe_items(workspace, item_types):
            entry["action"] = "update" if entry["id"] else "create"
            print(f"[check] {entry['type']} '{entry['name']}' would be {entry['action']}d", flush=True)
            items.append(entry)
        return items
    fabric_cicd.publish_all_items(workspace)
    return describe_items(workspace, item_types)


def main(stdin=None, fabric_cicd_module=None):
    # fabric-cicd logs to standard error; one stream keeps the panel's log in order.
    sys.stderr = sys.stdout
    try:
        config = read_config(stdin if stdin is not None else sys.stdin.buffer)
    except Exception as error:  # noqa: BLE001 - reported to the panel as one line
        emit_result(False, error=f"Invalid deploy settings: {error}")
        return 1
    try:
        if fabric_cicd_module is None:
            import fabric_cicd as fabric_cicd_module
        items = run(config, fabric_cicd_module)
    except Exception as error:  # noqa: BLE001 - reported to the panel as one line
        message = str(error).strip() or type(error).__name__
        emit_result(False, error=f"{type(error).__name__}: {message}")
        return 1
    emit_result(True, items=items)
    return 0


if __name__ == "__main__":
    sys.exit(main())
