import json
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import tauri_ci_gate as ci
import tauri_release_packages as packages


SOURCE = 'a' * 40
IDENTITY = packages.package_identity('2.3.8', SOURCE, '12345', 'Linux')
REPO = 'onevalar/token-plan'


class ReleasePackageGateTests(unittest.TestCase):
    def setUp(self):
        self.run = {
            'id': 12345, 'head_repository': {'full_name': REPO},
            'path': '.github/workflows/release.yml', 'status': 'completed',
            'event': 'push', 'head_branch': 'v2.3.8', 'head_sha': SOURCE,
        }
        self.jobs = [
            {'name': f'tauri / build / package ({os})', 'conclusion': 'success', 'steps': [
                {'name': 'Verify packaged updater signature', 'conclusion': 'success'},
                {'name': 'Record signed release package', 'conclusion': 'success'},
            ]} for os in packages.RUNNERS.values()
        ]

    def test_failed_ui_does_not_invalidate_successful_package_jobs(self):
        self.run['conclusion'] = 'failure'
        packages.validate_run(self.run, self.jobs, REPO, IDENTITY)

    def test_mismatched_tag_commit_and_workflow_are_rejected(self):
        for details in (
            {'head_branch': 'v2.3.9'}, {'head_sha': 'b' * 40},
            {'path': '.github/workflows/ci.yml'}, {'head_repository': {'full_name': 'other/fork'}},
        ):
            with self.subTest(details=details), self.assertRaises(ValueError):
                packages.validate_run({**self.run, **details}, self.jobs, REPO, IDENTITY)

    def test_missing_signature_verification_is_rejected(self):
        self.jobs[0]['steps'][0]['conclusion'] = 'skipped'
        with self.assertRaisesRegex(ValueError, 'not signed and recorded'):
            packages.validate_run(self.run, self.jobs, REPO, IDENTITY)

    def test_only_a_trusted_main_dispatch_can_supply_packages(self):
        main_run = {**self.run, 'event': 'workflow_dispatch', 'head_branch': 'main'}
        with self.assertRaisesRegex(ValueError, 'did not use the main packaging workflow'):
            packages.validate_run(main_run, self.jobs, REPO, IDENTITY)
        main_run['referenced_workflows'] = [
            {'path': f'{REPO}/.github/workflows/tauri-preview.yml@{SOURCE}', 'ref': 'refs/heads/main'},
        ]
        with patch.object(packages.subprocess, 'run') as git:
            packages.validate_run(main_run, self.jobs, REPO, IDENTITY)
        git.assert_called_once_with(['git', 'merge-base', '--is-ancestor', SOURCE, 'origin/main'], check=True)

    def test_manifest_rejects_modified_assets_and_wrong_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / 'target'
            bundle = target / 'release' / 'bundle'
            bundle.mkdir(parents=True)
            files = [bundle / f'TokenPlan{suffix}' for suffix in packages.SUFFIXES['Linux']]
            for file in files:
                file.write_bytes(b'package bytes')
            with patch.object(packages.subprocess, 'check_output', return_value=SOURCE + '\n'):
                packages.record(target, root, IDENTITY)
            manifest = root / packages.manifest_filename('Linux')
            self.assertEqual(json.loads(manifest.read_text())['source'], SOURCE)
            packages.verify(root, IDENTITY)
            with self.assertRaisesRegex(ValueError, 'different source, version or run'):
                packages.verify(root, {**IDENTITY, 'run_id': '23456'})
            files[0].write_bytes(b'modified bytes')
            with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
                packages.verify(root, IDENTITY)

    def test_universal_mac_bundle_includes_the_transition_feed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / 'target'
            bundle = target / 'universal-apple-darwin' / 'release' / 'bundle'
            bundle.mkdir(parents=True)
            for suffix in packages.SUFFIXES['macOS'][:-1]:
                (bundle / f'TokenPlan{suffix}').write_bytes(b'package bytes')
            appcast = root / 'appcast.xml'
            appcast.write_text('<rss/>')
            identity = {**IDENTITY, 'platform': 'macOS'}
            with patch.object(packages.subprocess, 'check_output', return_value=SOURCE + '\n'):
                packages.record(target, root, identity)
            packages.verify(root, identity)
            appcast.unlink()
            with self.assertRaisesRegex(ValueError, 'package file ending in appcast.xml'):
                packages.verify(root, identity)


class MainRegressionGateTests(unittest.TestCase):
    def test_exact_push_is_required(self):
        run = {'path': '.github/workflows/ci.yml', 'event': 'push', 'head_branch': 'main',
               'head_sha': SOURCE, 'head_repository': {'full_name': REPO}}
        self.assertTrue(ci.matching_run(run, REPO, SOURCE))
        for change in ({'event': 'pull_request'}, {'head_sha': 'b' * 40}, {'head_branch': 'test'}):
            self.assertFalse(ci.matching_run({**run, **change}, REPO, SOURCE))

    def test_missing_or_failed_shards_block_promotion(self):
        jobs = [{'name': name, 'conclusion': 'success'} for name in sorted(ci.EXPECTED)]
        ci.check_jobs(jobs)
        with self.assertRaisesRegex(ValueError, 'missing successful regression jobs'):
            ci.check_jobs(jobs[:-1])
        jobs[-1]['conclusion'] = 'failure'
        with self.assertRaisesRegex(ValueError, 'missing successful regression jobs'):
            ci.check_jobs(jobs)

    def test_different_test_workflow_requires_fresh_checks(self):
        with patch.object(ci.subprocess, 'run') as git, patch.object(ci, 'gh_json') as gh:
            git.return_value.returncode = 1
            ci.find_run(REPO, SOURCE, 'b' * 40)
        gh.assert_not_called()

    def test_pending_main_ci_can_be_adopted_but_failed_ci_cannot(self):
        common = {'path': '.github/workflows/ci.yml', 'event': 'push', 'head_branch': 'main',
                  'head_sha': SOURCE, 'head_repository': {'full_name': REPO}}
        runs = {'workflow_runs': [
            {**common, 'id': 1, 'status': 'completed', 'conclusion': 'failure'},
            {**common, 'id': 2, 'status': 'queued', 'conclusion': None},
        ]}
        output = StringIO()
        with patch.object(ci.subprocess, 'run') as git, patch.object(ci, 'gh_json', return_value=runs), redirect_stdout(output):
            git.return_value.returncode = 0
            ci.find_run(REPO, SOURCE, SOURCE)
        self.assertEqual(output.getvalue().strip(), '2')


if __name__ == '__main__':
    unittest.main()
