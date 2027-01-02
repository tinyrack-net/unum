"""Read-only checks inside the offline transition's locked snapshot."""

import json
import os
import subprocess
from pathlib import Path

# The primary account is seeded by migration. Starting an unconfigured server
# can also record bootstrap and initialize agent_profiles, but setup writes the
# primary marker together with credentials, LLM settings and policy.
_SETUP = """
SELECT s.value IS NOT NULL,
       btrim(s.value, E' \\t\\n\\r') = 'true',
       NULLIF(btrim(a.password_hash), '') IS NOT NULL OR EXISTS (
           SELECT FROM public.oidc_identities i WHERE i.owner_id=a.id
           AND btrim(i.issuer)<>'' AND btrim(i.identity_hash)<>''
       ),
       a.password_hash IS NOT NULL OR a.role <> 'admin' OR a.status <> 'active'
       OR a.display_name <> 'Admin'
       OR EXISTS (SELECT FROM public.accounts WHERE is_primary=0)
       OR EXISTS (SELECT FROM public.settings WHERE key NOT IN ('agent_profiles','setup_completed'))
       OR EXISTS (SELECT FROM public.oidc_identities)
       OR EXISTS (SELECT FROM public.sessions)
       OR EXISTS (SELECT FROM public.password_reset)
       OR EXISTS (SELECT FROM public.account_audit WHERE action <> 'bootstrap')
       OR EXISTS (SELECT FROM public.conversations WHERE is_main=0 OR item_count>0)
       OR EXISTS (SELECT FROM public.attachments)
       OR EXISTS (SELECT FROM public.capsule_projects)
       OR EXISTS (SELECT FROM public.scheduled_tasks)
       OR EXISTS (SELECT FROM public.projects)
       OR EXISTS (SELECT FROM public.notes),
       EXISTS (SELECT FROM public.account_audit WHERE action='bootstrap')
FROM public.accounts a LEFT JOIN public.settings s
ON s.owner_id=a.id AND s.key='setup_completed'
WHERE a.is_primary=1 AND a.id='00000000-0000-4000-8000-000000000001'
"""


def _check_profiles(rows):
    server = Path(os.environ.get("UNUM_REBASELINE_SERVER", ""))
    if not server.is_absolute() or not server.is_file():
        raise ValueError(
            "agent_profiles requires an absolute UNUM_REBASELINE_SERVER path"
        )
    # Preserve the exact stored JSON (including duplicate fields). No libpq,
    # server configuration, credentials or input data in the child's arguments.
    try:
        result = subprocess.run(
            [server, "--check-restored-data"],
            check=False,
            input=json.dumps([raw for (raw,) in rows]).encode(),
            env={k: os.environ[k] for k in ("SystemRoot",) if k in os.environ},
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=60,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise ValueError("agent_profiles checker unavailable") from None
    if (
        result.returncode
        or result.stdout != f"agent_profiles ok: {len(rows)}\n".encode()
    ):
        raise ValueError("agent_profiles rejected or incompatible checker")


def validate_accounts(db):
    state = db.execute(_SETUP).fetchone()
    if not state:
        raise ValueError("missing primary")
    present, valid, bound, configured, bootstrapped = state
    if present and not valid:
        raise ValueError("invalid setup flag")
    if present and not bound:
        raise ValueError("unbound administrator")
    # Without the audit marker accounts::bootstrap may overwrite a restored email.
    if present and not bootstrapped:
        raise ValueError("missing account bootstrap audit")
    if not present and configured:
        raise ValueError("missing primary setup_completed")
    with db.cursor(name="restored_profiles") as cursor:
        cursor.execute("SELECT value FROM public.settings WHERE key='agent_profiles'")
        while rows := cursor.fetchmany(32):
            _check_profiles(rows)
