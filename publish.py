# Writes version.json (version, notes.txt as release notes, SHA-256 of every file in app/).
# To ship an update: copy new files into app/, raise $AppVersion in app/Unmusique.ps1, edit notes.txt, run this, commit, push.
import hashlib, json, os, re, sys
here=os.path.dirname(os.path.abspath(__file__)); app=os.path.join(here,'app')
src=open(os.path.join(app,'Unmusique.ps1'),encoding='utf-8-sig').read()
notes_p=os.path.join(here,'notes.txt')
if os.path.exists(notes_p):   # copy the notes into the app so the blue "updated" window can show them
    ps=os.path.join(app,'Unmusique.ps1'); raw=open(ps,'rb').read(); bom=raw.startswith(b'\xef\xbb\xbf')
    t=raw.decode('utf-8-sig').replace('\r\n','\n')
    n=open(notes_p).read().strip().replace("'@","' @")
    t=re.sub(r"(\$AppNotes = @'\n).*?(\n'@)", lambda m: m.group(1)+n+m.group(2), t, count=1, flags=re.S)
    open(ps,'wb').write((b'\xef\xbb\xbf' if bom else b'')+t.replace('\n','\r\n').encode('utf-8'))
    src=t
ver=re.search(r"\$AppVersion = '([\d.]+)'",src).group(1)
files={f:hashlib.sha256(open(os.path.join(app,f),'rb').read()).hexdigest() for f in sorted(os.listdir(app))}
notes_p=os.path.join(here,'notes.txt'); notes=open(notes_p).read().strip() if os.path.exists(notes_p) else ''
json.dump({'version':ver,'notes':notes,'files':files},open(os.path.join(here,'version.json'),'w'),indent=2)
print(ver, len(files), 'files')
