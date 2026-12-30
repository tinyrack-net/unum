"""Select a complete, trusted CI run and bind stale-build consent to its SHA."""
import json
import os
import re
import subprocess
from pathlib import Path


def api(path):
    return json.loads(subprocess.check_output(['gh', 'api', f'repos/{os.environ["GH_REPO"]}/{path}']))


# Only GitHub's own unassigned hosted-runner cancellation can be deferred.
# A failed test, a manually cancelled run or missing evidence is not capacity.
MAC = 'local-runner (macos-latest)'
NOT_ACQUIRED = 'The job was not acquired by Runner of type hosted even after multiple attempts'
REQUIRED = {
    'local-runner (ubuntu-24.04)', 'local-runner (windows-latest)',
    'version', 'web', 'rust', 'flutter', 'images (amd64, ubuntu-24.04)',
    'images (arm64, ubuntu-24.04-arm)', 'publish-preview', 'installation-bundles',
}


def only_mac_unassigned(run, get):
    page = get(f'actions/runs/{run["id"]}/jobs?filter=latest&per_page=100')
    jobs = page['jobs']
    # A finished run can retain a stale in_progress status on a successful
    # job. Require both the final success conclusion and the completion time.
    def finished(job):
        return job['status'] == 'completed' or (
            job['status'] == 'in_progress' and job['conclusion'] == 'success' and job.get('completed_at')
        )

    if len(jobs) != page['total_count'] or not all(finished(j) for j in jobs):
        return False
    mac = [j for j in jobs if j['name'] == MAC]
    if len(mac) != 1 or not REQUIRED.issubset(j['name'] for j in jobs if j['conclusion'] == 'success'):
        return False
    for job in jobs:
        if job['name'] == MAC or job['conclusion'] == 'success':
            continue
        if job['conclusion'] != 'skipped' or job['name'] not in ('visual-gate', 'envd'):
            return False
    job = mac[0]
    if not (job['conclusion'] in ('cancelled', 'failure') and job['labels'] == ['macos-latest']
            and job.get('runner_id') == 0 and job.get('runner_name') == '' and job.get('steps') == []):
        return False
    annotations = get(f'check-runs/{job["id"]}/annotations?per_page=100')
    return [a['message'] for a in annotations if a['annotation_level'] == 'failure'] == [NOT_ACQUIRED]


def eligible(run, repo, get=api):
    return (
        run['status'] == 'completed'
        and run['head_branch'] == 'main' and run['head_repository']['full_name'] == repo
        and run['path'] == '.github/workflows/ci.yml'
        and (run['event'] == 'push' or (
            run['event'] == 'workflow_dispatch' and run['actor']['login'] == 'github-actions[bot]'
        ))
        and (run['conclusion'] == 'success' or (
            run['conclusion'] == 'failure' and only_mac_unassigned(run, get)
        ))
    )


def choose(repo, requested, get=api):
    if requested:
        if not re.fullmatch('[1-9][0-9]*', requested):
            raise SystemExit('Invalid run ID')
        runs = [get(f'actions/runs/{requested}')]
    else:
        runs = get('actions/workflows/ci.yml/runs?branch=main&status=completed&per_page=100')['workflow_runs']
    for run in runs:
        if not eligible(run, repo, get):
            continue
        artifacts = get(f'actions/runs/{run["id"]}/artifacts?name=server-release')['artifacts']
        if any(a['name'] == 'server-release' and not a['expired'] for a in artifacts):
            return run
        # Older artifacts expire first. Do not silently fall back after deletion.
        break
    raise SystemExit('No eligible main CI run with a live server-release artifact. Run a fresh main build.')


def confirm(repo, run, approved, summary, get=api):
    sha = run['head_sha']
    head = get('git/ref/heads/main')['object']['sha']
    base = f'https://github.com/{repo}'
    print(f'### [CI run {run["id"]}]({base}/actions/runs/{run["id"]})\n\n'
          f'Build: `{sha}`  \nmain: `{head}`\n', file=summary)
    if run['conclusion'] != 'success':
        print('**macOS deferred:** GitHub assigned no runner. The Mac client must pass the checks '
              'before upload. Retry Unum release clients on the published tag with `darwin-arm64`.', file=summary)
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
