"""Read only local development rows. Never execute an import file as SQL."""
from pathlib import Path
import json, re, os, subprocess, tomllib, collections

os.umask(0o077)
base = Path.home()/'WeChatProjects'
out = Path(__file__).resolve().parents[1]/'.runtime/projects-dev/snapshots'
out.mkdir(mode=0o700, parents=True, exist_ok=False)
body = base/'miniprogram-bodytest/server/.runtime/development/development-import.sql'
cfg = tomllib.loads((base/'miniprogram-meetup/server/vhttpd/vhttpd.local.toml').read_text())['resources']['db']['meetup-local']
if (cfg['host'], int(cfg['port']), cfg['database']) != ('127.0.0.1',3306,'meetup'):
    raise RuntimeError('Local fixture database required')

def save(name, records):
    buckets = collections.defaultdict(list)
    for collection, key, text in records:
        row = json.loads(text)
        if key != row.get('_id') or not re.fullmatch('[a-zA-Z0-9_-]{1,128}',key):
            raise ValueError('Invalid development document ID')
        buckets[collection].append(row)
    if not buckets: raise ValueError('Empty development snapshot')
    with (out/(name+'.json')).open('x') as f:
        json.dump(buckets,f,ensure_ascii=False)
    print(name, {k:len(v) for k,v in buckets.items()})

def body_rows():
    for line in body.read_text().splitlines():
        if not line.startswith('INSERT INTO wcf_documents '): continue
        app, env, collection, key, text = [bytes.fromhex(h).decode() for h in re.findall(r'0x([a-fA-F0-9]+) USING utf8mb4',line)]
        yield collection,key,text

save('bodytest', body_rows())
sql = """START TRANSACTION READ ONLY;
SELECT collection_name,doc_id,HEX(CAST(body AS CHAR CHARACTER SET utf8mb4))
FROM wcf_documents WHERE app_id='meetup-local' AND env_id='local' ORDER BY collection_name,doc_id;
ROLLBACK"""
rows = subprocess.check_output(['mysql','--no-defaults','--protocol=TCP','-h127.0.0.1','-P3306','--connect-timeout=3',
    '--user',cfg['username'],'--database','meetup','-Nr','-e',sql],
    env={**os.environ,'MYSQL_PWD':cfg['password']},text=True)
save('meetup', ((c,k,bytes.fromhex(h).decode()) for c,k,h in (line.split('\t') for line in rows.splitlines())))
