#!/usr/bin/env python3
"""Bind signed packages to their source, version and successful GitHub build."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess


RUNNERS = {'macOS': 'macos-26', 'Windows': 'windows-latest', 'Linux': 'ubuntu-22.04'}
SUFFIXES = {
    'macOS': ('.dmg', '.app.tar.gz', '.app.tar.gz.sig', 'appcast.xml'),
    'Windows': ('-setup.exe', '-setup.exe.sig'),
    'Linux': ('.deb', '.AppImage', '.AppImage.sig'),
}
WORKFLOWS = {'.github/workflows/release.yml', '.github/workflows/tauri-release.yml'}


def package_identity(version, source, run_id, platform):
    if not re.fullmatch(r'\d+\.\d+\.\d+', version):
        raise ValueError('Expected an approved stable package version')
    if not re.fullmatch(r'[0-9a-f]{40}', source) or not re.fullmatch(r'[1-9][0-9]*', run_id):
        raise ValueError('Expected the package source commit and workflow run ID')
    return {'version': version, 'source': source, 'run_id': run_id, 'platform': platform}


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def package_checksums(paths, platform):
    files = [p for p in paths if p.is_file() and p.name.endswith(
        ('.dmg', '.app.tar.gz', '.sig', 'appcast.xml', '-setup.exe', '.deb', '.AppImage'))]
    for suffix in SUFFIXES[platform]:
        if sum(p.name.endswith(suffix) for p in files) != 1:
            raise ValueError(f'Expected one {platform} package file ending in {suffix}')
    if len(files) != len(SUFFIXES[platform]):
        raise ValueError(f'Unexpected {platform} package files')
    return {p.name: sha256(p) for p in files}


def manifest_filename(platform):
    return f'release-package-{platform}.json'


def record(target, transition, identity):
    source = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
    if source != identity['source']:
        raise ValueError('Actual checkout differs from the requested package source')
    paths = list((target / 'release' / 'bundle').rglob('*'))
    for bundle in target.glob('*/release/bundle'):
        paths.extend(bundle.rglob('*'))
    platform = identity['platform']
    if platform == 'macOS':
        paths.append(transition / 'appcast.xml')
    manifest = {**identity, 'sha256': package_checksums(paths, platform)}
    (target.parent / manifest_filename(platform)).write_text(json.dumps(manifest, indent=2) + '\n')


def verify(root, identity):
    platform = identity['platform']
    files = list(root.rglob('*'))
    manifests = [p for p in files if p.name == manifest_filename(platform) and p.is_file()]
    if len(manifests) != 1:
        raise ValueError(f'Missing or duplicate signed package manifest for {platform}')
    manifest = json.loads(manifests[0].read_text())
    if any(manifest.get(key) != value for key, value in identity.items()):
        raise ValueError(f'{platform} package belongs to a different source, version or run')
    if manifest.get('sha256') != package_checksums(files, platform):
        raise ValueError(f'{platform} package checksum mismatch')
    print(f'Verified {platform} {identity["version"]} from run {identity["run_id"]}')


def validate_run(run, jobs, repo, identity):
    source, version, run_id = (identity[k] for k in ('source', 'version', 'run_id'))
    if (str(run['id']) != run_id or run['head_repository']['full_name'] != repo
            or run['path'] not in WORKFLOWS or run['status'] != 'completed'):
        raise ValueError('The selected run must be a completed release workflow in this repository')
    if run['event'] == 'push':
        if run['head_branch'] != f'v{version}' or run['head_sha'] != source:
            raise ValueError('The package run targeted a different tag or source')
    elif run['event'] == 'workflow_dispatch' and run['head_branch'] == 'main':
        workflow = f'{repo}/.github/workflows/tauri-preview.yml@{run["head_sha"]}'
        if not any(ref['path'] == workflow and ref['ref'] == 'refs/heads/main'
                   for ref in run.get('referenced_workflows', [])):
            raise ValueError('The manual release did not use the main packaging workflow')
        subprocess.run(['git', 'merge-base', '--is-ancestor', run['head_sha'], 'origin/main'], check=True)
    else:
        raise ValueError('Package reuse requires a tag push or a release dispatched from main')
    for os_label in RUNNERS.values():
        matching = [job for job in jobs if job['name'].endswith(f' / package ({os_label})')]
        if len(matching) != 1 or matching[0]['conclusion'] != 'success':
            raise ValueError(f'Package job for {os_label} did not complete successfully')
        steps = {step['name']: step['conclusion'] for step in matching[0]['steps']}
        if any(steps.get(name) != 'success' for name in
               ('Verify packaged updater signature', 'Record signed release package')):
            raise ValueError(f'Package for {os_label} was not signed and recorded by the release build')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('command', choices=['record', 'verify', 'reuse'])
    parser.add_argument('path', nargs='?', type=Path)
    parser.add_argument('transition', nargs='?', type=Path)
    parser.add_argument('--platform', choices=RUNNERS)
    args = parser.parse_args()
    identity = package_identity(os.environ['RELEASE_VERSION'], os.environ['RELEASE_SOURCE'],
                                os.environ['RELEASE_PACKAGE_RUN'], args.platform)
    if args.command == 'reuse':
        repo = os.environ['GITHUB_REPOSITORY']
        run_path = f'repos/{repo}/actions/runs/{identity["run_id"]}'
        run = json.loads(subprocess.check_output(['gh', 'api', run_path]))
        pages = json.loads(subprocess.check_output(['gh', 'api', '--paginate', '--slurp',
                                                    f'{run_path}/jobs?per_page=100']))
        validate_run(run, [job for page in pages for job in page['jobs']], repo, identity)
    elif args.command == 'record':
        record(args.path, args.transition, identity)
    elif args.platform:
        verify(args.path, identity)
    else:
        if {p.name for p in args.path.iterdir()} != {f'tauri-{platform}' for platform in RUNNERS}:
            raise ValueError('Expected exactly the three platform artifacts')
        for platform in RUNNERS:
            verify(args.path / f'tauri-{platform}', {**identity, 'platform': platform})


if __name__ == '__main__':
    main()
