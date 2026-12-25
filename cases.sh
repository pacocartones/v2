set -u
BASE_SHA=09473722554f9996a22b9abbcea1ad75f68c2e52
OLD_SHA=a5455e27af03f2b83e1eb779a7e61b987680950a
{
sudo systemctl start postgresql.service
for i in $(seq 30); do pg_isready -q && break; sleep 1; done
sudo -u postgres psql -qc "DROP DATABASE IF EXISTS mf" -c "DROP ROLE IF EXISTS mf" -c "CREATE ROLE mf LOGIN SUPERUSER PASSWORD 'mf'"
go build -o /tmp/mf-target .
for s in $BASE_SHA $OLD_SHA; do
  git worktree list | grep -q "/tmp/wt-$s" || git worktree add --detach /tmp/wt-$s $s
  (cd /tmp/wt-$s && go build -o /tmp/mf-$s .)
done
} >/tmp/mf-setup.log 2>&1
export RUN_MIGRATIONS=1 CREATE_ADMIN=1 ADMIN_USERNAME=admin ADMIN_PASSWORD=test1234 LISTEN_ADDR=127.0.0.1:18080 FETCHER_ALLOW_PRIVATE_NETWORKS=1 DISABLE_SCHEDULER_SERVICE=1 POLLING_LIMIT_PER_HOST=0
export DATABASE_URL="postgres://mf:mf@127.0.0.1/mf?sslmode=disable"
cat >/tmp/mf-driver.py <<'P'
import base64,hashlib,http.server,json,os,subprocess,sys,threading,time,urllib.error,urllib.request
BASE,OLD='/tmp/mf-'+sys.argv[1],'/tmp/mf-'+sys.argv[2]
feeds={}
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s):
        b=feeds.get(s.path,b''); s.send_response(200 if b else 404)
        s.send_header('Content-Type','application/feed+json'); s.send_header('Content-Length',str(len(b))); s.end_headers(); s.wfile.write(b)
    def log_message(s,*a): pass
threading.Thread(target=http.server.ThreadingHTTPServer(('127.0.0.1',18081),H).serve_forever,daemon=True).start()
A={'Authorization':'Basic '+base64.b64encode(b'admin:test1234').decode(),'Content-Type':'application/json'}
def api(m,p,b=None):
    r=urllib.request.Request('http://127.0.0.1:18080'+p,data=None if b is None else json.dumps(b).encode(),headers=A,method=m)
    try:
        with urllib.request.urlopen(r,timeout=30) as q:
            t=q.read(); return q.status,json.loads(t) if t else None
    except urllib.error.HTTPError as e: return e.code,json.loads(e.read() or b'{}')
def start(binary):
    p=subprocess.Popen([binary],stdout=open('/tmp/mf-server.log','ab'),stderr=subprocess.STDOUT)
    for _ in range(80):
        try: api('GET','/v1/me'); return p
        except OSError: time.sleep(.25)
    raise SystemExit('server did not start')
def stop(p): p.terminate(); p.wait()
def fresh():
    subprocess.run(['sudo','-u','postgres','psql','-qc','DROP DATABASE IF EXISTS mf WITH (FORCE)','-c','CREATE DATABASE mf OWNER mf'],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
S='http://127.0.0.1:18081/'
def doc(*items): return b'{"version":"https://jsonfeed.org/version/1.1","title":"T","home_page_url":"'+S.encode()+b'","items":['+b','.join(items)+b']}'
def item(i,n=1,url=True,ext=False,att=None):
    if isinstance(i,str): i=i.encode()
    f=[i] if i else []
    if url: f.append(b'"url":"%sp%d"'%(S.encode(),n))
    if ext: f.append(b'"external_url":"%se%d"'%(S.encode(),n))
    f.append(b'"title":"t%d","content_html":"c%d"'%(n,n))
    if att is not None: f.append(b'"attachments":[{"url":"%s%d.mp3","mime_type":"audio/mpeg"%s}]'%(S.encode(),n,(','+att if att else '').encode()))
    return b'{'+b','.join(f)+b'}'
CONTROL=item('"id":"control-new"',n=99)
# Every one of these loads on the base. Two items each: the form under test and a plain neighbour.
SEED={
 'plain text id':item('"id":"abc"'),
 'id that is a URL':item('"id":"https://example.org/a?b=1&c=2"'),
 'id of digits as text':item('"id":"49699333"'),
 'id "1.0" as text':item('"id":"1.0"'),
 'id "null" and "true" as text':item('"id":"null"'),
 'id with spaces around':item('"id":"  abc  "'),
 'id of spaces only':item('"id":"   "'),
 'id with escapes':item('"id":"\\u0061\\/b\\"c\\\\d\\n\\u00e9\\ud83d\\ude00"'),
 'id with a NUL escape':item('"id":"a\\u0000b"'),
 'id with a lone surrogate':item('"id":"x\\ud800y"'),
 'id with invalid UTF-8 bytes':item(b'"id":"x\xff\xfey"'),
 'id of 100000 characters':item('"id":"'+'k'*100000+'"'),
 'id with HTML signs':item('"id":"<a&b>\\u003c"'),
 'empty id':item('"id":""'),
 'null id':item('"id":null'),
 'no id':item(''),
 'no id, external_url only':item('',url=False,ext=True),
 'no id, no url':item('',url=False),
 'key written ID':item('"ID":"abc"'),
 'key twice, second wins':item('"id":"abc","id":"def"'),
 'key twice, text then null':item('"id":"abc","id":null'),
 'keys id text and ID null':item('"id":"abc","ID":null'),
 'integer size and duration':item('"id":"a"',att='"size_in_bytes":89970236,"duration_in_seconds":6629'),
 'size and duration null':item('"id":"a"',att='"size_in_bytes":null,"duration_in_seconds":null'),
 'size -1, duration -1':item('"id":"a"',att='"size_in_bytes":-1,"duration_in_seconds":-1'),
 'size -0, duration 0':item('"id":"a"',att='"size_in_bytes":-0,"duration_in_seconds":0'),
 'size of largest int64':item('"id":"a"',att='"size_in_bytes":9223372036854775807'),
 'size twice, number then null':item('"id":"a"',att='"size_in_bytes":77,"size_in_bytes":null'),
}
def entries(fid): return api('GET','/v1/feeds/%d/entries?order=id&direction=asc&limit=100'%fid)[1]['entries']
def slim(es): return [(e['id'],e['hash'],[(z['id'],z['size']) for z in e['enclosures'] or []]) for e in es]
def upgrade(label,target):
    fresh(); p=start(BASE); st={}
    for k,(name,it) in enumerate(SEED.items()):
        path='/s%d.json'%k; feeds[path]=doc(it,item('"id":"neighbour"',n=2))
        c,r=api('POST','/v1/feeds',{'feed_url':S[:-1]+path,'category_id':1})
        if c!=201: st[name]=(path,None,str(r)); continue
        es=entries(r['feed_id']); api('PUT','/v1/entries',{'entry_ids':[e['id'] for e in es],'status':'read'})
        st[name]=(path,r['feed_id'],slim(es))
    stop(p); p=start(target)
    for name,(path,fid,before) in st.items():
        if fid is None: print('[%s] stored: %s\tNOT STORED %s'%(label,name,before),flush=True); continue
        feeds[path]=doc(SEED[name],item('"id":"neighbour"',n=2),CONTROL)
        c,_=api('PUT','/v1/feeds/%d/refresh'%fid)
        es=entries(fid); old=[e for e in es if e['id'] in {b[0] for b in before}]; new=[e for e in es if e not in old]
        same=slim(old)==before and all(e['status']=='read' for e in old)
        print('[%s] stored: %s\trefresh %d; stored %d, unchanged and still read: %s; new entries: %s'%(label,name,c,len(before),same,[e['title'] for e in new]),flush=True)
    stop(p)
known={hashlib.sha256(v.encode()).hexdigest():v for v in ['a','1','1.0','7','-0','0','-5','1e+21','1E3','9'*400,S+'p1',S+'p2']}
def show(fid):
    return '; '.join('hash of %s'%known.get(x['hash'],x['hash'][:8])[:40]+(' size %s'%[z['size'] for z in x['enclosures']] if x['enclosures'] else '')+' reading %d'%x['reading_time'] for x in entries(fid))
def new(label,target):
    fresh(); p=start(target); k=[0]
    def add(name,*its):
        k[0]+=1; path='/n%d.json'%k[0]; feeds[path]=doc(*its)
        c,r=api('POST','/v1/feeds',{'feed_url':S[:-1]+path,'category_id':1})
        ok=c==201
        print('[%s] new: %s\t%s'%(label,name,'%d entries: %s'%(len(entries(r['feed_id'])),show(r['feed_id'])) if ok else 'rejected: '+r.get('error_message','')[-60:]),flush=True)
        return path,(r['feed_id'] if ok else None)
    def again(name,path,fid,*its):
        if fid is None: print('[%s] refresh: %s\tno feed'%(label,name),flush=True); return
        feeds[path]=doc(*its); c,_=api('PUT','/v1/feeds/%d/refresh'%fid)
        print('[%s] refresh: %s\t%d, %d entries: %s'%(label,name,c,len(entries(fid)),show(fid)),flush=True)
    add('"1" and "1" in one feed',item('"id":"1"'),item('"id":"1"',n=2))
    a=add('1 and "1" in one feed',item('"id":1'),item('"id":"1"',n=2))
    again('same feed again',*a,item('"id":1'),item('"id":"1"',n=2))
    add('1 and 1.0 in one feed',item('"id":1'),item('"id":1.0',n=2))
    b=add('id 7',item('"id":7'))
    again('id 7 becomes "7"',*b,item('"id":"7"'))
    for v in ('0','-0','-5','1e+21','1E3','9'*400,'true','[1]','[]','{"id":1}'): add('id '+v[:12],item('"id":'+v))
    for v in ('"-5"','"0"','"+5"','" 12 "','"1_000"','"0x10"','99999999999999999999','"99999999999999999999"','"-99999999999999999999"','[5]','true'):
        add('size '+v,item('"id":"a"',att='"size_in_bytes":'+v))
    for v in ('0','-1','-1.5','1e300','6629','"01:50:29"','""','{}','[1]','true'):
        add('duration '+v,item('"id":"a"',att='"duration_in_seconds":'+v))
    stop(p)
for label,t in (('target','/tmp/mf-target'),('a5455e27',OLD)): upgrade(label,t); new(label,t)
P
python3 -I /tmp/mf-driver.py $BASE_SHA $OLD_SHA || { tail -20 /tmp/mf-setup.log /tmp/mf-server.log >&2; exit 1; }
exit 0
