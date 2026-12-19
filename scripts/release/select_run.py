"""Select a complete, trusted CI run and bind stale-build consent to its SHA."""
import json
import os
import re
import subprocess
from pathlib import Path


def api(path):
    return json.loads(subprocess.check_output(['gh', 'api', f'repos/{os.environ["GH_REPO"]}/{path}']))


def eligible(run, repo):
    return (
        run['conclusion'] == 'success' and run['status'] == 'completed'
        and run['head_branch'] == 'main' and run['head_repository']['full_name'] == repo
        and run['path'] == '.github/workflows/ci.yml'
        and (run['event'] == 'push' or (
            run['event'] == 'workflow_dispatch' and run['actor']['login'] == 'github-actions[bot]'
        ))
    )


def choose(repo, requested, get=api):
    if requested:
        if not re.fullmatch('[1-9][0-9]*', requested):
            raise SystemExit('Invalid run ID')
        runs = [get(f'actions/runs/{requested}')]
    else:
        runs = get('actions/workflows/ci.yml/runs?branch=main&status=success&per_page=100')['workflow_runs']
    for run in runs:
        if not eligible(run, repo):
            continue
        artifacts = get(f'actions/runs/{run["id"]}/artifacts?name=server-release')['artifacts']
        if any(a['name'] == 'server-release' and not a['expired'] for a in artifacts):
            return run
        # Older artifacts expire first. Do not silently fall back after deletion.
        break
    raise SystemExit('No eligible successful main CI run with a live server-release artifact. Run a fresh main build.')


def confirm(repo, run, approved, summary, get=api):
    sha = run['head_sha']
    head = get('git/ref/heads/main')['object']['sha']
    base = f'https://github.com/{repo}'
    print(f'### [CI run {run["id"]}]({base}/actions/runs/{run["id"]})\n\n'
          f'Build: `{sha}`  \nmain: `{head}`\n', file=summary)
    if sha != head:
        comparison = get(f'compare/{sha}...{head}?per_page=1')
        if comparison['status'] != 'ahead':
            raise SystemExit('Build is not an ancestor of current main')
        print(f'**Older build**: [review {comparison["ahead_by"]} excluded commits]'
              f'({base}/compare/{sha}...{head}). To approve, run again with '
              f'`run_id={run["id"]}` and `approve_sha={sha}`.', file=summary)
        if not approved:
            raise SystemExit(f'Older build: {sha}; main: {head}. Review the run summary before approving.')
    if approved and approved != sha:
        raise SystemExit('Approval does not match selected build')
    return head


if __name__ == '__main__':
    repo = os.environ['GH_REPO']
    run = choose(repo, os.getenv('RUN_ID'))
    with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as summary:
        head = confirm(repo, run, os.getenv('APPROVE_SHA'), summary)
    Path('run.json').write_text(json.dumps(run))
    with open(os.environ['GITHUB_ENV'], 'a') as env:
        print(f'RUN_ID={run["id"]}\nREVIEWED_HEAD={head}', file=env)
