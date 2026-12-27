import runpy
import unittest
from pathlib import Path

wrapper = runpy.run_path(str(Path(__file__).with_name('universal-aria2.py')))


class ArchiveTests(unittest.TestCase):
    def test_release_selection(self):
        for url in ('SILICON', 'UNIVERSAL'):
            self.assertEqual(wrapper['pinned'](['--split=16',wrapper[url]]),
                             ['--split=16',wrapper['UNIVERSAL']])

    def test_unknown_urls_blocked(self):
        for args in ([], ['https://example.invalid/file'], [wrapper['SILICON'],wrapper['UNIVERSAL']]):
            with self.assertRaises(SystemExit):
                wrapper['pinned'](args)


if __name__ == '__main__':
    unittest.main()
