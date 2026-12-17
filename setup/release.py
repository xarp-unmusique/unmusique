# Publishes the current version as a GitHub Release (tag v<version>) with the installer attached.
# Run after publish.py + git push.
import json, os, re, subprocess, sys
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
cl = json.load(open(os.path.join(root, 'app', 'changelog.json'), encoding='utf-8'))[0]
ver = cl['version']; repo = 'xarp-unmusique/unmusique'
sha = subprocess.run(['git', 'rev-parse', 'HEAD'], cwd=root, capture_output=True, text=True, check=True).stdout.strip()
body = ('**' + cl['tags'] + '**\n\n' if cl.get('tags') else '') + '\n'.join('- ' + n for n in cl['notes']) + \
       '\n\n**Install:** download `Unmusique-Setup.zip` below, unzip it and run `Unmusique Setup.exe`. Already have Unmusique? It updates itself.'
def gh(*a, inp=None):
    r = subprocess.run(['gh', 'api', *a], input=inp, capture_output=True, text=True)
    return r.returncode, r.stdout, r.stderr
rc, out, err = gh('repos/%s/releases/tags/v%s' % (repo, ver))
if rc == 0:
    rel = json.loads(out)
    gh('-X', 'PATCH', 'repos/%s/releases/%d' % (repo, rel['id']), '-f', 'body=' + body)
    for a in rel.get('assets', []):
        if a['name'] == 'Unmusique-Setup.zip': gh('-X', 'DELETE', 'repos/%s/releases/assets/%d' % (repo, a['id']))
else:
    rc, out, err = gh('-X', 'POST', 'repos/%s/releases' % repo, '-f', 'tag_name=v' + ver, '-f', 'target_commitish=' + sha,
                      '-f', 'name=Unmusique ' + ver, '-f', 'body=' + body, '-F', 'make_latest=true')
    if rc: print('release failed:', err or out); sys.exit(1)
    rel = json.loads(out)
up = rel['upload_url'].split('{')[0] + '?name=Unmusique-Setup.zip'
r = subprocess.run(['gh', 'api', '-X', 'POST', up, '-H', 'Content-Type: application/zip', '--input', os.path.join(root, 'Unmusique Setup.zip')], capture_output=True, text=True)
if r.returncode: print('upload failed:', r.stderr or r.stdout); sys.exit(1)
print('released', ver, rel['html_url'])
