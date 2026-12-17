# Writes version.json (version, short summary tags, SHA-256 of every file in app/).
# notes.txt: first line "tags: Bug fixes, Quality of life, New features" (shown on the red prompt),
# the rest is the detailed log (shown only in the blue "Updated" window).
# To ship an update: copy new files into app/, raise $AppVersion in app/Unmusique.ps1, edit notes.txt, run this, commit, push.
import hashlib, json, os, re, sys
here=os.path.dirname(os.path.abspath(__file__)); app=os.path.join(here,'app')
src=open(os.path.join(app,'Unmusique.ps1'),encoding='utf-8-sig').read()
notes_p=os.path.join(here,'notes.txt')
raw_notes=open(notes_p,encoding='utf-8').read().strip() if os.path.exists(notes_p) else ''
tags=[]
if raw_notes.lower().startswith('tags:'):
    first,_,rest=raw_notes.partition('\n'); tags=[t.strip() for t in first[5:].split(',') if t.strip()]; raw_notes=rest.strip()
if not tags: tags=['Fixes and improvements']
if os.path.exists(notes_p):   # copy the notes into the app so the blue "updated" window can show them
    ps=os.path.join(app,'Unmusique.ps1'); raw=open(ps,'rb').read(); bom=raw.startswith(b'\xef\xbb\xbf')
    t=raw.decode('utf-8-sig').replace('\r\n','\n')
    n=raw_notes.replace("'@","' @")
    t=re.sub(r"(\$AppNotes = @'\n).*?(\n'@)", lambda m: m.group(1)+n+m.group(2), t, count=1, flags=re.S)
    open(ps,'wb').write((b'\xef\xbb\xbf' if bom else b'')+t.replace('\n','\r\n').encode('utf-8'))
    src=t
ver=re.search(r"\$AppVersion = '([\d.]+)'",src).group(1)
# every version's notes, newest first, for the Logs page in the app
import datetime
cl_p=os.path.join(app,'changelog.json')
try: cl=json.load(open(cl_p,encoding='utf-8'))
except Exception: cl=[]
lines=[l.strip().lstrip('-').lstrip('\u2022').strip() for l in raw_notes.splitlines() if l.strip()] or ['Fixes and improvements']
cl=[e for e in cl if e.get('version')!=ver]
cl.insert(0,{'version':ver,'date':datetime.date.today().isoformat(),'tags':', '.join(tags),'notes':lines})
json.dump(cl,open(cl_p,'w',encoding='utf-8'),ensure_ascii=False,indent=1)
files={f:hashlib.sha256(open(os.path.join(app,f),'rb').read()).hexdigest() for f in sorted(os.listdir(app))}
json.dump({'version':ver,'notes':' \u00b7 '.join(tags),'tags':tags,'files':files},open(os.path.join(here,'version.json'),'w'),indent=2)
print(ver, len(files), 'files')
# rebuild the downloadable installer so new people get this version straight away
import shutil, subprocess
if shutil.which('x86_64-w64-mingw32-gcc'):
    subprocess.run([sys.executable, os.path.join(here, 'setup', 'build.py')], check=True)
else:
    print('WARNING: mingw-w64 missing, "Unmusique Setup.zip" was NOT rebuilt')
