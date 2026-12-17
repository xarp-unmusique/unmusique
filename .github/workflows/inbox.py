# Community inbox: Unmusique publishes profiles and presets straight from the app (no account needed) to an ntfy.sh
# topic. Every few minutes this picks them up, checks each one, and adds it to community/*.json.
# Who's who: each Unmusique install has its own key pair; everything it publishes is signed with it. A profile
# belongs to the key that first published it, so nobody else can change it or take its username.
import base64, hashlib, io, json, os, re, sys, time, unicodedata, urllib.request
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.asymmetric import padding, rsa

TOPIC = 'unmusique-community-df5613571f70'
STATE = 'community/inbox_state.json'
PROFILES = 'community/profiles.json'
PRESETS = 'community/presets.json'
BLOCKED = 'community/blocked.json'
AVATARS = 'community/avatars'
MAX_PER_RUN = 60

def load(p, d):
    try: return json.load(open(p, encoding='utf-8'))
    except Exception: return d
def save(p, v): json.dump(v, open(p, 'w', encoding='utf-8'), ensure_ascii=False, indent=1)
def clean(s, n):
    s = ''.join(ch for ch in str(s or '') if unicodedata.category(ch)[0] not in 'C')
    return re.sub(r'\s+', ' ', s).strip()[:n]
def get(url, limit=2_000_000):
    req = urllib.request.Request(url, headers={'User-Agent': 'unmusique-inbox'})
    with urllib.request.urlopen(req, timeout=30) as r: return r.read(limit)

def verify(env):
    # env: {"v":1,"data":"<json>","n":"<b64 modulus>","e":"<b64 exponent>","sig":"<b64>"}
    n = int.from_bytes(base64.b64decode(env['n']), 'big'); e = int.from_bytes(base64.b64decode(env['e']), 'big')
    if n.bit_length() < 2000: raise ValueError('key too small')
    pub = rsa.RSAPublicNumbers(e, n).public_key()
    data = env['data'].encode('utf-8')
    pub.verify(base64.b64decode(env['sig']), data, padding.PKCS1v15(), hashes.SHA256())
    owner = hashlib.sha256(base64.b64decode(env['n'])).hexdigest()[:16]
    return owner, json.loads(env['data'])

def save_avatar(owner, b64):
    from PIL import Image
    raw = base64.b64decode(b64)
    if len(raw) > 400_000: raise ValueError('picture too big')
    im = Image.open(io.BytesIO(raw)); im.load()
    im = im.convert('RGB')
    w, h = im.size; s = min(w, h)
    im = im.crop(((w - s) // 2, (h - s) // 2, (w - s) // 2 + s, (h - s) // 2 + s)).resize((128, 128), Image.LANCZOS)
    os.makedirs(AVATARS, exist_ok=True)
    path = '%s/%s.jpg' % (AVATARS, owner)
    im.save(path, 'JPEG', quality=86)
    return path

def main():
    state = load(STATE, {'since': '12h', 'seen': []})
    profiles = load(PROFILES, []); presets = load(PRESETS, []); blocked = set(load(BLOCKED, []))
    seen = set(state.get('seen', []))
    url = 'https://ntfy.sh/%s/json?poll=1&since=%s' % (TOPIC, state.get('since') or '12h')
    try: lines = get(url, 20_000_000).decode('utf-8', 'replace').splitlines()
    except Exception as ex:
        if 'since' in url and state.get('since') != '12h':
            lines = get('https://ntfy.sh/%s/json?poll=1&since=12h' % TOPIC, 20_000_000).decode('utf-8', 'replace').splitlines()
        else: raise
    changed = False; done = 0; last = state.get('since')
    for ln in lines:
        try: ev = json.loads(ln)
        except Exception: continue
        if ev.get('event') != 'message': continue
        mid = ev.get('id'); last = mid or last
        if not mid or mid in seen: continue
        seen.add(mid)
        if done >= MAX_PER_RUN: continue
        try:
            body = ev.get('message') or ''
            if ev.get('attachment') and ev['attachment'].get('url'):
                if int(ev['attachment'].get('size') or 0) > 600_000: raise ValueError('too big')
                body = get(ev['attachment']['url'], 700_000).decode('utf-8')
            env = json.loads(body)
            owner, d = verify(env)
            if owner in blocked: continue
            if abs(time.time() - float(d.get('time') or 0)) > 86400 * 2: raise ValueError('stale')
            kind = d.get('kind')
            if kind == 'profile':
                user = re.sub(r'[^A-Za-z0-9_]', '', str(d.get('username') or ''))[:24]
                if not user: raise ValueError('no username')
                if any(p.get('username', '').lower() == user.lower() and p.get('owner') != owner for p in profiles):
                    print('username taken:', user); continue
                old = next((p for p in profiles if p.get('owner') == owner), None)
                link = clean(d.get('link'), 120)
                if link and not re.match(r'^https://[^\s<>"]+$', link): link = ''
                color = str(d.get('color') or '')
                if not re.match(r'^#[0-9A-Fa-f]{6}$', color): color = '#8F6BFF'
                avatar = (old or {}).get('avatar', '')
                if d.get('avatar_b64'):
                    try: avatar = save_avatar(owner, d['avatar_b64'])
                    except Exception as ex: print('avatar skipped:', ex)
                elif d.get('avatar_clear'): avatar = ''
                rec = {'owner': owner, 'username': user, 'display': clean(d.get('display'), 32) or user, 'bio': clean(d.get('bio'), 160),
                       'artist': clean(d.get('artist'), 40), 'link': link, 'color': color, 'avatar': avatar,
                       'joined': (old or {}).get('joined') or time.strftime('%Y-%m-%d', time.gmtime(ev.get('time') or time.time()))}
                profiles = [p for p in profiles if p.get('owner') != owner] + [rec]
                changed = True; done += 1
            elif kind == 'preset':
                gains = [round(max(-12.0, min(12.0, float(g))), 1) for g in d.get('gains', [])]
                if len(gains) != 10: raise ValueError('bad gains')
                name = clean(d.get('name'), 32)
                if not name: raise ValueError('no name')
                pid = 100000 + int(hashlib.sha1(mid.encode()).hexdigest()[:7], 16)
                if sum(1 for p in presets if p.get('owner') == owner and p.get('made') == time.strftime('%Y-%m-%d')) >= 20: raise ValueError('daily limit')
                presets.insert(0, {'id': pid, 'name': name, 'author': clean(d.get('author'), 24), 'username': re.sub(r'[^A-Za-z0-9_]', '', str(d.get('username') or ''))[:24],
                                   'owner': owner, 'github': '', 'note': clean(d.get('note'), 120), 'gains': gains,
                                   'preamp': round(max(0.0, min(12.0, float(d.get('preamp') or 0))), 1), 'bass': bool(d.get('bass')),
                                   'made': time.strftime('%Y-%m-%d', time.gmtime(ev.get('time') or time.time()))})
                presets = presets[:500]; changed = True; done += 1
            elif kind == 'unpublish':
                pid = int(d.get('id') or 0)
                before = len(presets); presets = [p for p in presets if not (p.get('id') == pid and p.get('owner') == owner)]
                changed = changed or len(presets) != before
        except Exception as ex:
            print('skipped', mid, ex)
    state['since'] = last or state.get('since') or '12h'
    state['seen'] = list(seen)[-800:]
    save(STATE, state)
    if changed: save(PROFILES, profiles); save(PRESETS, presets)
    print('processed', done)

if __name__ == '__main__': main()
