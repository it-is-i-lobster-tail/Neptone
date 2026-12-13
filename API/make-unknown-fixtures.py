#!/usr/bin/env python3 -I
"""Derives `unknown-*.json` fixtures from recorded ones: every enum the app consumes gets a
value no server sends today, and extra items of an unknown `kind` are added, as a newer
NeptoneD might. Run after capture-fixtures.sh.

Usage: make-unknown-fixtures.py FIXTURE_DIR
"""
import copy
import json
import os
import sys

root = sys.argv[1]


def load(name):
    with open(os.path.join(root, name)) as f:
        return json.load(f)


def save(name, value):
    with open(os.path.join(root, name), 'w') as f:
        json.dump(value, f, separators=(',', ':'))
        f.write('\n')


FUTURE = 'from_the_future'

me = load('me.json')
me['role'] = FUTURE
me['account']['role'] = FUTURE
me['device']['source'] = FUTURE
me['grants'].append({'library_id': 'videos', 'media_kinds': [FUTURE]})
me['grants'][0]['media_kinds'].append(FUTURE)
save('unknown-me.json', me)

sync = load('sync-snapshot.json')
changes = sync['changes']
track = next(c for c in changes if c['kind'] == 'music_track')
changes.append({'id': 'v1', 'kind': FUTURE, 'op': 'upsert', 'reason': FUTURE, 'item': {'kind': FUTURE, FUTURE: {'id': 'v1'}}})
changes.append({'id': 'v2', 'kind': FUTURE, 'op': 'delete', 'reason': FUTURE})
moved = copy.deepcopy(track)
moved['op'] = FUTURE
changes.append(moved)
for change in changes:
    if 'reason' in change:
        change['reason'] = FUTURE
save('unknown-sync.json', sync)

search = load('search.json')
search['results'].append({'kind': FUTURE, FUTURE: {'id': 'v1', 'title': 'Video'}})
save('unknown-search.json', search)

home = load('home.json')
unknown_item = {'kind': FUTURE, FUTURE: {'id': 'v1'}}
home['recently_added'].append(unknown_item)
home['recently_played'].append(unknown_item)
home['continue_listening'].append({'item': unknown_item, 'position_ms': 1000, 'updated_at': '2026-12-13T10:37:58Z'})
save('unknown-home.json', home)

favourites = load('favourites.json')
favourites['favourites'].append({'kind': FUTURE, 'id': 'v1', 'favourited_at': '2026-12-13T10:37:58Z'})
save('unknown-favourites.json', favourites)

download = load('download-ready.json')
download['state'] = 'ready'
download['kind'] = FUTURE
download['profile'] = FUTURE
extra = copy.deepcopy(download['files'][0])
extra['kind'] = FUTURE
extra['state'] = FUTURE
download['files'][0]['kind'] = FUTURE
download['files'].append(extra)
save('unknown-download.json', download)

representations = load('representations-track.json')
future = copy.deepcopy(representations['representations'][0])
future['profile'] = FUTURE
representations['representations'].append(future)
save('unknown-representations.json', representations)
