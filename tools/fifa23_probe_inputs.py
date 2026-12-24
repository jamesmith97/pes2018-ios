#!/usr/bin/env python3
"""Blank stand-ins for the FIFA 23 build inputs, so the runner probe can link and pack the iPad app without game files.

Usage: fifa23_probe_inputs.py <touchline23 checkout> <output directory>"""
import os, pathlib, re, shutil, subprocess, sys

GAME = '01001C8016B4E000'
tl, out = (pathlib.Path(p).resolve() for p in sys.argv[1:3])
profile = out / 'profile' / GAME
shutil.copytree(tl / 'dm/games' / GAME, profile)

# Two modules in the layout gen_embed.py expects: text page, data page, key page, patch page
patched = out / 'patched'
patched.mkdir()
builds = {}
for row in (profile / 'game.tsv').read_text().splitlines():
    if row.startswith('build\tv196608\t'):
        builds = dict(field.split('=') for field in row.split('\t')[3:])
for name in ('main', 'sdk'):
    (patched / f'{name}.patched.bin').write_bytes(bytes(0x10000))
    head = {'BUILD_ID': builds[name], 'TEXT_END': '0x4000', 'PATCH_OFF': '0xc000', 'KEY_PAGE_OFF': '0x8000',
            'KEY_PAGE_SIZE': '0x4000', 'FILE_IMAGE_LEN': '0x8000'}
    (patched / f'{name}.fixups.tsv').write_text(''.join(f'# {k}\t{v}\n' for k, v in head.items()))
    for table in ('gates', 'cuts', 'obs'):
        (patched / f'{name}.{table}.tsv').write_text('')

chain = re.search(r'DMSH_CHAIN "(.*)"', (tl / 'dm/gfx/nvn/dmsh_chain.h').read_text())[1]
env = dict(os.environ, DM_GAME=GAME, DM_GAMES_DIR=str(out / 'profile'), DM_GAMES_FIRST='1')
digest = subprocess.run([sys.executable, tl / 'dm/gfx/tools/dmsh_chain.py', '--inputs'], env=env,
                        capture_output=True, text=True, check=True).stdout.strip()
library = out / 'ios' / f'b-{chain}'
library.mkdir(parents=True)
(library / 'probe_b.metallib').write_bytes(b'')
(library / 'inputs.tsv').write_text(f'game\t{GAME}\ninputs\t{digest}\n')
(profile / 'c1_full.tsv').write_text(f'# chain b-{chain} inputs {digest} probe\n')
(out / 'RomFS').mkdir()
