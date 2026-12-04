"""Visio reads select the disk or live path without starting a VM in this suite."""
import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / 'scripts/visio.py'
spec = importlib.util.spec_from_file_location('visio_read_cli', SCRIPT)
visio = importlib.util.module_from_spec(spec)
spec.loader.exec_module(visio)


class VisioReadTests(unittest.TestCase):
    def command(self, *options):
        args = ['visio.py', 'render', '--vm', 'test', '--file', "C:/drawings/A's.vsdx",
                '--page', '第一页', '--out', 'C:/out', *options]
        with patch.object(sys, 'argv', args), patch.object(visio, 'run_guest', return_value=0) as guest:
            self.assertEqual(visio.main(), 0)
        return guest.call_args

    def test_snapshot_does_not_attach_to_active_user_document(self):
        call = self.command('--saved-copy', '--timeout', '15', '--guest-helper', 'C:/scripts/reader.ps1')
        script = call.args[1]
        self.assertIn("A''s.vsdx", script)
        self.assertIn('$seconds=15', script)
        self.assertIn('$savedCopyOnly=$true', script)
        self.assertIn('Get-FileHash', script)
        self.assertGreater(call.kwargs['cleanup_grace'], 0)

    def test_default_render_preserves_live_document_then_uses_private_reader(self):
        script = self.command().args[1]
        self.assertIn('$savedCopyOnly=$false', script)
        helper = SCRIPT.with_name('render-copy.ps1').read_text()
        self.assertLess(helper.index('GetActiveObject'), helper.index('Start-Process'))
        self.assertIn('$live.FullName -ne $path', helper)
        self.assertNotIn('OpenEx', script)
