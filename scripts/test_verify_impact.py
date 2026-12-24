import contextlib
import io
import json
import shutil
import subprocess as sp
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import verify_impact as impact


class Impact(unittest.TestCase):
    def test_base(self):
        for base, refs, expected in [(None, b'', 'HEAD'), (None, b'refs/heads/main\n', 'main'),
                                     ('topic', b'', 'topic')]:
            with self.subTest(base=base), patch.object(impact, '_git', return_value=refs) as git:
                impact._changes([], base)
                git.assert_any_call('merge-base', '--', expected, 'HEAD')

    def test_worktree_coordinates(self):
        # Exercise real Git without commits or changes to the user's index.
        with tempfile.TemporaryDirectory() as tmp, contextlib.chdir(tmp):
            git = impact._git
            git('init', '-q')
            source = Path('app/lib/x [1].dart')
            source.parent.mkdir(parents=True)
            source.write_text('first\nmiddle\nlast\n')
            git('add', '.')
            tree = git('write-tree')
            source.write_text('staged\nmiddle\nlast\n')
            git('add', '.')
            source.write_text('staged\nmiddle\nnew\nlines\n')
            other = Path('app/lib/y.dart')
            other.write_text('int y = 1;\n')
            def run(*args):
                return tree if args[0] == 'merge-base' else git(*args)
            with patch.object(impact, '_git', run):
                self.assertEqual(impact._changes([source.as_posix(), other.as_posix()], 'HEAD'),
                                 {source.as_posix(): [[1, 1], [3, 2]], other.as_posix(): None})
                source.write_text('first\nlast\n')
                self.assertEqual(impact._changes([source.as_posix()], 'HEAD')[source.as_posix()], [[1, 0]])

    def test_aggregate_only(self):
        files = ['app/lib/private.dart', 'README.md']
        output = io.StringIO()
        response = {**dict.fromkeys(impact.FIELDS, 1), 'unexpected': 'private'}
        with patch.object(impact, '_changes', return_value={files[0]: None}), \
             patch.object(impact, 'native', return_value=(['dart'], {})), \
             patch.object(sp, 'run', return_value=sp.CompletedProcess([], 0, json.dumps(response))), \
             contextlib.redirect_stdout(output):
            self.assertIsNone(impact.observe(files, None))
        self.assertIn('files=1 lib=1 untracked=1', output.getvalue())
        self.assertNotIn('private', output.getvalue())
        self.assertEqual(files, ['app/lib/private.dart', 'README.md'])

    def test_failure_nonfatal(self):
        for error in (SystemExit('private'), sp.TimeoutExpired('private', 30), ValueError('private')):
            out, err = io.StringIO(), io.StringIO()
            with patch.object(impact, '_changes', side_effect=error), \
                 contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                self.assertIsNone(impact.observe(['app/lib/a.dart']))
            self.assertEqual(out.getvalue(), '')
            self.assertNotIn('private', err.getvalue())
            self.assertIn('Selection unchanged', err.getvalue())

    def test_non_dart(self):
        with patch.object(impact, '_changes') as git:
            impact.observe(['scripts/verify.py'])
            git.assert_not_called()

    def test_analyzer_fixture(self):
        app = Path(__file__).resolve().parents[1] / 'app'
        config = app / '.dart_tool/package_config.json'
        dart = shutil.which('dart')
        if not config.exists() or not dart or dart.startswith('/mnt/'):
            self.skipTest('requires existing native Dart SDK and package config')
        with tempfile.TemporaryDirectory() as tmp, contextlib.chdir(tmp):
            Path('test').mkdir()
            Path('lib').mkdir()
            Path('lib/a.dart').write_text('class Model {\n int go() => 1;\n int skip() => 2;\n}\n')
            Path('lib/b.dart').write_text('int extra = 1;\n')
            Path('lib/c.dart').write_text('void broken(\n')
            for i, body in enumerate(['Model();', 'obj.go();', 'extra;', 'skip();', "print('go'); // Model", '']):
                Path(f'test/{i}_test.dart').write_text('void main() {\n' + body + '\n}\n')
            changes = {'app/lib/a.dart': [[2, 1]], 'app/lib/b.dart': None, 'app/lib/c.dart': [[1, 1]],
                       'app/lib/missing.dart': [[0, 0]], 'app/test/5_test.dart': None}
            result = sp.check_output([dart, f'--packages={config}', str(app / 'tool/verify_impact.dart')],
                                     input=json.dumps(changes).encode(), timeout=30)
            self.assertEqual(json.loads(result), dict(lines=2, declarations=2, symbols=3, candidates=4,
                                                      tests=6, unknown=2, unknownTests=0))
