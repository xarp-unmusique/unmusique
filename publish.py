# Writes version.json (version, notes.txt as release notes, SHA-256 of every file in app/).
# To ship an update: copy new files into app/, raise $AppVersion in app/Unmusique.ps1, edit notes.txt, run this, commit, push.
import hashlib, json, os, re, sys
here=os.path.dirname(os.path.abspath(__file__)); app=os.path.join(here,'app')
src=open(os.path.join(app,'Unmusique.ps1'),encoding='utf-8-sig').read()
ver=re.search(r"\$AppVersion = '([\d.]+)'",src).group(1)
files={f:hashlib.sha256(open(os.path.join(app,f),'rb').read()).hexdigest() for f in sorted(os.listdir(app))}
notes_p=os.path.join(here,'notes.txt'); notes=open(notes_p).read().strip() if os.path.exists(notes_p) else ''
json.dump({'version':ver,'notes':notes,'files':files},open(os.path.join(here,'version.json'),'w'),indent=2)
print(ver, len(files), 'files')
