"""Unit tests for .github/scripts/repo_lint.py."""
from pathlib import Path
import importlib.util
import subprocess
import tempfile
import unittest

LINT_PATH = Path(__file__).resolve().with_name('repo_lint.py')
spec = importlib.util.spec_from_file_location('repo_lint', LINT_PATH)
repo_lint = importlib.util.module_from_spec(spec)
spec.loader.exec_module(repo_lint)


def _init_min_repo(root: Path):
    (root / '.github' / 'workflows').mkdir(parents=True)
    (root / '.github' / 'workflows' / 'ci.yml').write_text(
        'on:\n  push:\n    paths:\n      - "projects/demo/**"\n', encoding='utf-8'
    )
    (root / 'projects' / 'demo').mkdir(parents=True)
    (root / 'projects' / 'demo' / 'README.md').write_text('# demo\n', encoding='utf-8')
    (root / 'README.md').write_text('[demo](./projects/demo/)\n', encoding='utf-8')
    (root / 'AGENTS.md').write_text('# rules\n', encoding='utf-8')
    (root / '.gitignore').write_text('.DS_Store\n', encoding='utf-8')
    subprocess.run(['git', '-C', str(root), 'init', '-q'], check=True)
    subprocess.run(['git', '-C', str(root), 'add', '.'], check=True)


class RepoLintTests(unittest.TestCase):
    def test_valid_repo_passes(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _init_min_repo(root)
            self.assertEqual(repo_lint.check_repo(root), [])

    def test_rejects_bad_root_slug_missing_paths_and_forbidden_file(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _init_min_repo(root)
            (root / 'stray.py').write_text('x=1\n', encoding='utf-8')
            (root / 'projects' / 'Bad_Slug').mkdir()
            (root / '.github' / 'workflows' / 'bad.yml').write_text('on: [push]\n', encoding='utf-8')
            (root / 'projects' / 'demo' / '.DS_Store').write_bytes(b'x')
            subprocess.run(['git', '-C', str(root), 'add', '-f', 'projects/demo/.DS_Store'], check=True)

            errs = '\n'.join(repo_lint.check_repo(root))
            self.assertIn('Forbidden root entry: stray.py', errs)
            self.assertIn('Invalid project slug', errs)
            self.assertIn('missing paths filter', errs)
            self.assertIn('Forbidden tracked file: projects/demo/.DS_Store', errs)

    def test_allows_untracked_root_ds_store_but_rejects_tracked_root_ds_store(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            _init_min_repo(root)
            (root / '.DS_Store').write_bytes(b'x')
            self.assertEqual(repo_lint.check_repo(root), [])

            subprocess.run(['git', '-C', str(root), 'add', '-f', '.DS_Store'], check=True)
            errs = '\n'.join(repo_lint.check_repo(root))
            self.assertIn('Forbidden tracked file: .DS_Store', errs)


if __name__ == '__main__':
    unittest.main()
