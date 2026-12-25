"""dm/launcher.json for the preview, from the project's settings.tsv: the rows an iPad app shows, with plain defaults."""
import json, sys

out = []
for line in open(sys.argv[1], encoding='utf-8'):
    if not line.startswith('DM_'):
        continue
    env, kind, values, default, shown, section, label, note, meta = (line.rstrip('\n').split('\t') + [''] * 9)[:9]
    if shown == 'platform:mac' or shown.startswith('fixups:'):
        continue
    if values == 'languages':
        values = 'en-US=American English,es=Spanish,fr=French,de=German,it=Italian'
    if default.startswith(('DM_GAME_', 'build:')):
        default = {'DM_GAME_FPS_TARGET': '60', 'DM_GAME_OPMODE': '1', 'build:DM_LANG': 'en-US', 'DM_GAME_FPS_HOLD': 'on'}.get(default, '0')
    row = dict(env=env, kind=kind, label=label, note=note, default=default, section=section)
    if kind == 'choice':
        row['options'] = [v.split('=', 1) for v in values.split(',')]
    if kind == 'range':
        row['min'], row['max'], row['step'] = map(float, values.split(':'))
    if kind == 'toggle' and '/' in values:
        row['on'], row['off'] = values.split('/')
    row.update(kv.split('=', 1) for kv in meta.split(';') if kv)
    out.append(row)
json.dump({'settings': out}, sys.stdout, ensure_ascii=False)
