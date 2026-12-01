#!/usr/bin/env python3
"""Find and verify main-branch regression results for an exact release commit."""

import argparse
import json
import os
import subprocess


EXPECTED = {'CI', 'check / swift-tests'} | {
    f'check / interface ({platform}, {shard}/4)'
    for platform in ('macos', 'windows', 'linux') for shard in range(1, 5)
}
WORKFLOWS = ('.github/workflows/tauri-preview.yml', '.github/workflows/tauri-package.yml')


def matching_run(run, repo, source):
    return (run['path'] == '.github/workflows/ci.yml' and run['event'] == 'push'
            and run['head_branch'] == 'main' and run['head_sha'] == source
            and run['head_repository']['full_name'] == repo)


def check_jobs(jobs):
    successful = {job['name'] for job in jobs if job['conclusion'] == 'success'}
    missing = EXPECTED - successful
    if missing:
        raise ValueError(f'Main CI is missing successful regression jobs: {", ".join(sorted(missing))}')


def gh_json(*args):
    return json.loads(subprocess.check_output(['gh', *args], text=True))


def find_run(repo, source, workflow_sha):
    if subprocess.run(['git', 'diff', '--quiet', source, workflow_sha, '--', *WORKFLOWS]).returncode:
        return
    runs = gh_json('api', f'repos/{repo}/actions/workflows/ci.yml/runs', '--method', 'GET',
                   '-f', 'branch=main', '-f', 'event=push', '-f', f'head_sha={source}',
                   '-F', 'per_page=20')['workflow_runs']
    for run in runs:
        if matching_run(run, repo, source) and (run['status'] != 'completed' or run['conclusion'] == 'success'):
            print(run['id'])
            return


def wait_for_run(repo, source, run_id):
    run = gh_json('api', f'repos/{repo}/actions/runs/{run_id}')
    if not matching_run(run, repo, source):
        raise ValueError('The selected run is not main CI for the release commit')
    subprocess.run(['gh', 'run', 'watch', run_id, '--repo', repo, '--interval', '15', '--exit-status'], check=True)
    result = gh_json('run', 'view', run_id, '--repo', repo, '--json', 'status,conclusion,jobs')
    if result['status'] != 'completed' or result['conclusion'] != 'success':
        raise ValueError('Main CI did not complete successfully')
    check_jobs(result['jobs'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['find', 'wait'])
    parser.add_argument('source')
    parser.add_argument('workflow_sha_or_run_id')
    args = parser.parse_args()
    repo = os.environ['GITHUB_REPOSITORY']
    if args.command == 'find':
        find_run(repo, args.source, args.workflow_sha_or_run_id)
    else:
        wait_for_run(repo, args.source, args.workflow_sha_or_run_id)


if __name__ == '__main__':
    main()
