#!/usr/bin/python3
"""Pin the Apple Universal archive for the 26.3 release, preserving xcodes transport."""
import os
from pathlib import Path
import sys

BASE = 'https://download.developer.apple.com/Developer_Tools/Xcode_26.3/Xcode_26.3_'
UNIVERSAL = BASE + 'Universal.xip'
SILICON = BASE + 'Apple_silicon.xip'

def pinned(argv):
    indices = [i for i, v in enumerate(argv) if v.startswith(('http:', 'https:', 'ftp:'))]
    if len(indices) != 1 or argv[indices[0]] not in (UNIVERSAL, SILICON):
        raise SystemExit('Unexpected Xcode download source')
    args = list(argv)
    args[indices[0]] = UNIVERSAL
    return args

if __name__ == '__main__':
    binary = str(Path.home() / 'FleetOps/bin/aria2c')
    os.execv(binary, [binary, *pinned(sys.argv[1:])])
