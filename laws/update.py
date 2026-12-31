#!/usr/bin/env python3
"""법규등록부의 개정 확인. 국가법령정보센터(www.law.go.kr) 원문을 받아 laws.json을 다시 만든다.

쓰는 법: python3 laws/update.py            새로 받은 개정이 있으면 이름을 알려 주고 laws.json을 고친다
        python3 laws/update.py --show ID   그 개정의 이유와 바뀐 조문을 본다(요지를 쓸 때)
        python3 laws/update.py --guide     신규자 안내에 조문을 더했을 때 그 조문의 원문만 받는다
- 등록부의 줄은 base.json, 사람이 읽을 요지는 notes.json에 둔다. 개정 id마다 s 요지, d 확인할 일,
  m 할 일이 없으면 1, p 등록부 줄에 더할 문장 {줄 id: 문장}, nw 새로 넣을 줄(id는 base.json과 안 겹치게, q는 대상인지 확인이 필요하면 1).
  p와 nw는 하이바에서 사람이 확인해야 등록부에 들어간다. 원문을 보고만 쓰고, 문장 앞에 시행일을 적는다.
- 바뀐 조문은 바로 앞 시행일의 글과 조문 단위로 견줘서 뽑는다. 고쳐 쓰거나 지어내지 않는다.
- 별표와 서식은 글로 받지 못해 개정문에 적힌 이름만 뽑는다.
- 신규자 안내(guide/guide.json)의 장이 든 조문은 원문을 guide/law.json에 함께 만든다. 그 조문이 바뀌면 고칠 장을 알려 준다.
  장을 고친 뒤에는 그 장에 at(고친 날, 예: 20270428)을 적어야 하이바의 "법 개정 확인" 표시가 사라진다.
- 사이트가 자주 끊기므로 다시 받는다. 끝까지 못 받으면 laws.json을 고치지 않고 멈춘다.
"""
import difflib, hashlib, html, json, os, re, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
SITE = 'https://www.law.go.kr'
CACHE = os.environ.get('LAW_CACHE') or tempfile.mkdtemp(prefix='law')
SINCE = '20250101'  # 이 날 뒤에 시행된 개정부터 뽑는다
TODAY = datetime.now(timezone(timedelta(hours=9))).strftime('%Y%m%d')
# 약칭: [이름, 법령 id, 개정 내용을 뽑는지]
LAWS = {
    '산안법': ['산업안전보건법', '001766', 1],
    '산안령': ['산업안전보건법 시행령', '003786', 1],
    '산안칙': ['산업안전보건법 시행규칙', '007364', 1],
    '안전규칙': ['산업안전보건기준에 관한 규칙', '007363', 1],
    '중처법': ['중대재해 처벌 등에 관한 법률', '013993', 1],
    '중처령': ['중대재해 처벌 등에 관한 법률 시행령', '014159', 1],
}
LAWS.update({k: v + [0] for k, v in json.load(open(HERE + '/base.json', encoding='utf8'))['etc'].items()})


def get(path):
    p = os.path.join(CACHE, hashlib.md5((SITE + path).encode()).hexdigest())
    if os.path.exists(p):
        return open(p, encoding='utf8', errors='replace').read()
    # 같은 글을 두 곳에서 함께 받을 수 있어 받는 중인 파일 이름을 따로 쓴다
    t = f'{p}.{threading.get_ident()}'
    for _ in range(40):
        r = subprocess.run(['curl', '-sSfL', '--compressed', '--connect-timeout', '5', '-m', '40', '-A', 'Mozilla/5.0', '-o', t, SITE + path],
                           capture_output=True)
        if not r.returncode and os.path.getsize(t) > 500:
            os.replace(t, p)
            return open(p, encoding='utf8', errors='replace').read()
        time.sleep(1)
    raise SystemExit('받지 못했습니다: ' + path)


def text(s):
    s = re.sub(r'<(script|style)\b.*?</\1>', '', s, flags=re.S)
    s = re.sub(r'</(p|div|li|tr|h\d)>|<br\s*/?>', '\n', s)
    s = html.unescape(re.sub(r'<[^>]+>', '', s)).replace('\xa0', ' ')
    return '\n'.join(x for x in (re.sub(r'\s+', ' ', l).strip() for l in s.split('\n')) if x)


def history(i):
    s = get('/LSW/lsHstListR.do?lsId=' + i)
    out = [dict(seq=m[1], prom=m[2], no=m[3], ef=m[4], cur=m[5] == 'Y', how=re.sub(r'.*,\s*|\]\s*$', '', m[6].strip()))
           for m in re.finditer(r"lsViewLsHst2\('(\d+)', '(\d+)', '(\d+)', '(\d+)', '(\w)'.*?subtit1_1\">(.*?)</div>", s, re.S)]
    if not out:
        raise SystemExit('연혁을 읽지 못했습니다: ' + i)
    return out


def body(v):
    """시행일 하루에 실제로 시행되는 글만 받는다(efGubun=Y, nwJoYnInfo=N). 이 값이 없으면 나중에 시행될 글이 섞여 온다"""
    return get(f"/LSW/lsInfoR.do?lsiSeq={v['seq']}&efYd={v['ef']}&chrClsCd=010202&ancYnChk=0&efGubun=Y&nwJoYnInfo=N")


def articles(v):
    s = body(v)
    if 'id="arDivArea"' in s:  # 부칙 앞까지
        s = s[:s.rfind('<', 0, s.find('id="arDivArea"'))]
    s = s.replace('·', 'ㆍ').replace('&middot;', 'ㆍ')  # 가운뎃점 모양만 다른 글은 바뀐 것으로 보지 않는다
    out = {}
    s = re.sub(r'<a name="J\d+:\d+"[^>]*>\s*</a>', '\n', s)
    # 아직 시행되지 않은 글이 "[시행일: 2027. 4. 28.] 제51조"를 달고 지금 글 아래에 함께 오기도 한다
    for t in re.split(r'\n(?=제\d+조(?:의\d+)?\s*(?:\(|삭제))', '\n' + text(s)):
        m = re.match(r'제(\d+)조(?:의(\d+))?\s*(?:\(((?:[^()]|\([^()]*\))*)\))?\s*', t)
        if not m:
            continue  # 제명, 장, 절 제목
        t = re.sub(r'\n제\d+(?:장|절|관)(?:의\d+)?\s[^\n]*', '', t)
        e = re.search(r'\[시행일\s*:\s*(\d{4})\.\s*(\d+)\.\s*(\d+)\.?\s*\]\s*제' + m[1] + '조' + ('의' + m[2] if m[2] else '') + r'(?![의\d제])', t)
        if e and f'{e[1]}{int(e[2]):02d}{int(e[3]):02d}' > v['ef']:
            continue
        d = [''.join(f'{int(x):02d}' for x in y) for y in re.findall(r'(\d{4})\.\s*(\d+)\.\s*(\d+)\.', ' '.join(re.findall(r'[<\[][^<>\[\]]*(?:개정|신설|본조)[^<>\[\]]*[>\]]', t)))]
        out[m[1] + ('의' + m[2] if m[2] else '')] = [m[3] or '', t[m.end():].strip(), max(d, default='')]
    if len(out) < 5:
        raise SystemExit('조문을 읽지 못했습니다: ' + str(v))
    return out


TAG = re.compile(r'\s*[<\[][^<>\[\]]*(?:개정|신설|본조|전문|제목|종전|이동|삭제|시행일:)[^<>\[\]]*[>\]](?:\s*제\d+조[^\n가-힣]*(?:[제조의항호목및][^\n가-힣]*)*$)?', re.M)
plain = lambda t: re.sub(r'\s+', '', TAG.sub('', t))


def cut(old, new):
    """바뀐 줄만 남긴다. 안 바뀐 줄은 앞뒤 뜻이 통하게 첫 줄만 둔다"""
    a, b = [[y for y in (TAG.sub('', x).strip() for x in t.split('\n')) if y] for t in (old, new)]
    A, B = [plain(x) for x in a], [plain(x) for x in b]
    o, n = [], []
    for op, i, j, k, l in difflib.SequenceMatcher(None, A, B, False).get_opcodes():
        if op != 'equal':
            o += a[i:j]
            n += b[k:l]
    return '\n'.join(o), '\n'.join(n)


def diff(x, y):
    out = []
    for k in sorted(set(x) | set(y), key=lambda k: [int(n) for n in k.split('의')]):
        a, b = x.get(k), y.get(k)
        if a and b and a[0] == b[0] and plain(a[1]) == plain(b[1]):
            continue
        if not b and re.match('삭제', a[1]):
            continue
        gone = not b or re.match('삭제', b[1])
        o, n = cut(a[1] if a else '', b[1] if b and not gone else '')
        c = '삭제' if gone else '신설' if not a or re.match('삭제', a[1]) else '개정'
        if c == '신설':
            o = ''
        elif a and b and not gone and a[0] != b[0]:
            o, n = f'제목: {a[0]}\n{o}'.strip(), f'제목: {b[0]}\n{n}'.strip()
        if o or n:
            m = re.findall(r'(\d{4})\.\s*(\d+)\.\s*(\d+)\.', ' '.join(re.findall(r'[<\[][^<>\[\]]*[>\]]', b[1]))) if b else []
            out.append(dict(a=k, t=(b if b and not gone else a)[0], c=c, o=o, n=n, m=max((f'{y}{int(m):0>2}{int(d):0>2}' for y, m, d in m), default='')))
    return out


def reason(v):
    t = text(get(f"/LSW/lsRvsDocInfoR.do?lsiSeq={v['seq']}&chrClsCd=010202"))
    i, j = t.find('【제정·개정이유】'), t.rfind('【제정·개정문】')
    if not 0 <= i < j:
        raise SystemExit('개정이유를 읽지 못했습니다: ' + str(v))
    why, doc = t[i + 10:j], t[j + 9:]
    why = re.sub(r'(제정·개정문보기|전체 제정·개정이유보기|제정·개정이유보기|<법제처 제공>)', '', why)
    return re.sub(r'\n+', '\n', why).strip(), doc


def start(doc):
    """부칙의 시행일 글"""
    m = re.search(r'\n부칙[^\n]*\n(.*)', doc, re.S)
    if not m:
        return ''
    m = re.match(r'(?:제1조\s*\(시행일\)\s*)?(.*?)(?=\n제\d+조|\Z)', m[1], re.S)
    return m[1].strip()[:1500]


def make():
    base = json.load(open(HERE + '/base.json', encoding='utf8'))
    notes = json.load(open(HERE + '/notes.json', encoding='utf8'))
    want = {}
    for r in base['rows']:
        for k, a in r['a']:
            want.setdefault(k, set()).add(a)
    with ThreadPoolExecutor(6) as ex:
        H = dict(zip(LAWS, ex.map(lambda k: history(LAWS[k][1]), LAWS)))
        G, jobs = {}, []
        for k, h in H.items():
            h.sort(key=lambda v: (v['ef'], v['prom'], int(v['no'])))
            i = next((i for i, v in enumerate(h) if v['ef'] >= SINCE), len(h)) if LAWS[k][2] else len(h)
            G[k] = max(i, 1)
            jobs += [(body, v) for v in h[G[k] - 1:] if LAWS[k][2]] + [(body, v) for v in h if v['cur']]
            jobs += [(reason, v) for v in {v['seq']: v for v in h[G[k]:]}.values()]
        list(ex.map(lambda j: j[0](j[1]), jobs))
    laws, rev = {}, {}
    for k, h in H.items():
        cur = next(v for v in h if v['cur'])
        A = articles(cur)
        # 공포는 됐지만 아직 시행 전인 새 조문
        for v in h[G[k]:] if LAWS[k][2] else []:
            if v['ef'] > TODAY:
                A = {**articles(v), **A}
        laws[k] = dict(n=LAWS[k][0], ef=cur['ef'], no=cur['no'], prom=cur['prom'], w=LAWS[k][2],
                       next=sorted({v['ef'] for v in h if v['ef'] > TODAY}),
                       a={a: A[a][:1] + A[a][2:] if a in A else None for a in sorted(want.get(k, set()) | (set(A) if LAWS[k][2] else set()))})
        if not LAWS[k][2]:
            continue
        # 공포 한 번이 개정 한 건이고, 시행일이 여러 개면 조문마다 시행일(e)을 단다
        for p, v in zip(h[G[k] - 1:], h[G[k]:]):
            i = f"{k}-{v['no']}"
            if i not in rev:
                why, doc = reason(v)
                rev[i] = dict(i=i, k=k, no=v['no'], prom=v['prom'], how=v['how'], seq=v['seq'], efs=[x['ef'] for x in h if x['seq'] == v['seq']],
                              a=[], st=start(doc), doc=doc, why=why[:6000],
                              x=sorted(set(re.sub(r'\s+', '', m) for m in re.findall(r'별표\s*\d+(?:의\s*\d+)?|별지\s*제\s*\d+호(?:의\s*\d+)?\s*서식', doc))),
                              **notes.get(i, {}))
            rev[i]['a'] += [dict(d, e=v['ef']) for d in diff(articles(p), articles(v))]
    rev = list(rev.values())
    # 같은 날 시행되는 것은 글이 서로 같다. 개정문에 적힌 쪽에 붙인다. 둘 다 적혀 있으면 조문 끝의 개정일이 공포일과 같은 쪽에 붙인다
    for r in rev:
        for q in rev:
            if q is not r and q['k'] == r['k'] and set(q['efs']) & set(r['efs']):
                for d in [d for d in r['a'] if d['e'] in q['efs']]:
                    n = f"제{d['a'].split('의')[0]}조"
                    if n in q['doc'] and (n not in r['doc'] or d['m'] == q['prom'] != r['prom']):
                        r['a'].remove(d)
                        q['a'].append(d)
    for r in rev:
        del r['doc']
        for d in r['a']:
            del d['m']
    rev.sort(key=lambda r: (r['prom'], r['i']), reverse=True)
    return dict(at=TODAY, laws=laws, rev=rev)


GUIDE = os.path.join(os.path.dirname(HERE), 'guide')
EXTRA = {'형법': ['형법', '001692', 0]}  # 등록부에는 없고 신규자 안내에만 나오는 법령


# 관리감독자 보완교육(내용은 서버에만 있음)에 나오는 조문. 원문을 함께 받아 둔다
SEDU = {'산안법': '16 29 36 40 51 52 175', '산안령': '14 15', '산안칙': '26', '중처령': '4', '안전규칙': '13 32 35 37 38 43 168 331 332 335'}


def guide(new):
    """신규자 안내에 나오는 조문의 원문과, 안내를 쓴 뒤에 바뀌는 조문"""
    G = json.load(open(GUIDE + '/guide.json', encoding='utf8'))
    use, want = {}, {}
    for s in (s for c in G['chapters'] for s in c['L']):
        for x in s.get('l', []):
            k, a = x.split()[:2]
            want.setdefault(k, set()).add(a)
            use.setdefault((k, a), []).append(s)
    for k, v in SEDU.items():
        for a in v.split():
            want.setdefault(k, set()).add(a)
            use.setdefault((k, a), []).append(dict(t='관리감독자 보완교육', at=G['at']))
    A = {**LAWS, **EXTRA}
    out = dict(at=TODAY, laws={k: dict(n=v[0]) for k, v in A.items() if v[2] or k in want}, rev=[])
    P = GUIDE + '/law.json'
    old = json.load(open(P, encoding='utf8'))['laws'] if os.path.exists(P) else {}
    for k in sorted(want):
        cur = next(v for v in history(A[k][1]) if v['cur'])
        T = articles(cur)
        gone = want[k] - set(T)
        if gone:
            raise SystemExit(f'신규자 안내에 적힌 조문이 없습니다: {k} {sorted(gone)}')
        # 조 제목과 글. 개정 표시(<개정 ...>)는 뺀다
        out['laws'][k].update(ef=cur['ef'], no=cur['no'], a={a: [T[a][0], '\n'.join(y for y in (TAG.sub('', x).strip() for x in T[a][1].split('\n')) if y)] for a in sorted(want[k])})
        if not A[k][2]:
            for a, v in old.get(k, {}).get('a', {}).items():
                if a in want[k] and plain(v[1]) != plain(out['laws'][k]['a'][a][1]):
                    print(f'신규자 안내의 {k} {a}조가 바뀌었습니다. 개정 등록이 없는 법령이니 원문과 견주어 보세요')
    seen = set()
    for r in new['rev']:
        for d in r['a']:
            t = (r['k'], d['a'], d['e'])
            if t[:2] in use and d['e'] > G['at'] and t not in seen:
                seen.add(t)
                out['rev'].append(dict(k=r['k'], a=d['a'], e=d['e'], i=r['i']))
                L = [s['t'] for s in use[t[:2]] if s.get('at', '') < d['e']]
                if L:
                    print(f"신규자 안내에서 볼 장: {r['k']} {d['a']}조 ({d['e']} 시행) → {', '.join(L)}")
    json.dump(out, open(P, 'w', encoding='utf8'), ensure_ascii=False, separators=(',', ':'))


if __name__ == '__main__':
    P = HERE + '/laws.json'
    old = json.load(open(P, encoding='utf8')) if os.path.exists(P) else dict(rev=[], laws={})
    if '--guide' in sys.argv:  # 신규자 안내의 조문만 다시 받는다
        guide(old)
        sys.exit()
    new = make()
    if '--show' in sys.argv:
        r = next(r for r in new['rev'] if r['i'] == sys.argv[-1])
        print(json.dumps(r, ensure_ascii=False, indent=1))
        sys.exit()
    lost = {r['i'] for r in old['rev']} - {r['i'] for r in new['rev']}
    if lost:
        raise SystemExit('있던 개정이 빠졌습니다. laws.json을 고치지 않았습니다: ' + ', '.join(sorted(lost)))
    json.dump(new, open(P, 'w', encoding='utf8'), ensure_ascii=False, separators=(',', ':'))
    had = {r['i'] for r in old['rev']}
    for r in new['rev']:
        print('새 개정' if r['i'] not in had else '있던 개정', r['i'], r['how'], ','.join(r['efs']), f"조문 {len(r['a'])}개", '' if r.get('s') else '요지 없음')
    for k, l in new['laws'].items():
        for a, t in l['a'].items():
            if not t:
                print('조문 없음', k, a)
    guide(new)
