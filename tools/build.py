#!/usr/bin/env python3
"""Builds the plugin to install by hand: python3 tools/build.py

Writes dist/WaveformStereo/ (the folder for <config>/cache/Plugins/) and dist/WaveformStereo-<version>.zip,
with the version from src/WaveformStereo/install.xml. With --test, runs tests/*.t first.
"""
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / 'src' / 'WaveformStereo'


def run_tests():
    with tempfile.TemporaryDirectory() as tmp:
        lib = pathlib.Path(tmp) / 'Plugins'
        shutil.copytree(SRC, lib / 'WaveformStereo')
        fail = False
        for t in sorted((ROOT / 'tests').glob('*.t')):
            print(f'== {t.name}', flush=True)
            fail |= subprocess.run(['perl', f'-I{tmp}', str(t)]).returncode != 0
        return not fail


def main():
    if '--test' in sys.argv[1:] and not run_tests():
        raise SystemExit('tests failed')
    version = re.search(r'<version>([^<]+)</version>', (SRC / 'install.xml').read_text(encoding='utf-8')).group(1)
    dist = ROOT / 'dist'
    folder = dist / 'WaveformStereo'
    shutil.rmtree(folder, ignore_errors=True)
    shutil.copytree(SRC, folder, ignore=shutil.ignore_patterns('.DS_Store'))
    for old in dist.glob('WaveformStereo-*.zip'):
        old.unlink()
    with zipfile.ZipFile(dist / f'WaveformStereo-{version}.zip', 'w', zipfile.ZIP_DEFLATED) as z:
        for p in sorted(folder.rglob('*')):
            if p.is_file():
                z.write(p, p.relative_to(dist).as_posix())
    print(f'{folder}\n{dist}/WaveformStereo-{version}.zip')


if __name__ == '__main__':
    main()
