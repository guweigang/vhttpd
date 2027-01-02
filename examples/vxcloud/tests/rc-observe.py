"""Read-only sampling of one isolated soak fixture. No user or event data."""
import collections, glob, json, os, pathlib, re, subprocess, sys, time, tomllib
out = pathlib.Path(sys.argv[1])
assert re.fullmatch('/tmp/vxrc[.][a-zA-Z0-9]+', str(out))
def samples():
    return [json.loads(x) for x in (out/'samples.jsonl').read_text().splitlines() if x.endswith('}')]
ready = samples()[:3]
names = {r['env_id']: r['name'] for r in ready[:2]}
start = ready[2]
pid = str(start['pid'])
roots = [pathlib.Path(p).parent for p in glob.glob('/tmp/vxcloud-e2e.*/vhttpd.pid')
         if pathlib.Path(p).read_text().strip()==pid]
assert len(roots)==1
root=roots[0]
conf=tomllib.loads((root/'vhttpd.toml').read_text())
assert conf['engines']['vxcloud']['module_root']==str(out/'examples/vxcloud')
db=conf['resources']['db']['vxcloud']
assert db['host']=='127.0.0.1' and db['username']=='vxcloud_e2e' and db['database']=='vxcloud'
def query(sql):
    result=subprocess.run(['psql','-X','-w','-At','-h','127.0.0.1','-p',str(db['port']),'-U','vxcloud_e2e','-d','vxcloud','-c',sql],
            env={'PATH':os.environ['PATH'],'PGPASSWORD':db['password'],'PGCONNECT_TIMEOUT':'2'},capture_output=True,text=True,timeout=6,check=True)
    return [s.split('|') for s in result.stdout.splitlines()]
def rows(sql):
    results=query(sql)
    return [[names.get(env,'other'),*rest] for env,*rest in results]
def capture():
    metrics={'at':int(time.time()*1000)}
    metrics['load1']=os.getloadavg()[0]
    if sys.platform=='darwin':
        vm=subprocess.run(['vm_stat'],capture_output=True,text=True,timeout=3)
        metrics['vm_pages']={k:int(v) for k,v in re.findall(r'^(Swapins|Swapouts|Pageouts|Pages occupied by compressor):\s+(\d+)',vm.stdout,re.M)}
    metrics['rss_kb']=int(subprocess.check_output(['ps','-p',pid,'-o','rss=']).strip())
    metrics['jobs']=rows("SELECT env_id,function_name,task_state,attempts,wait_ms,duration_ms,last_error,cron_expr,created_ms,started_ms,due_ms FROM wcp_tasks")
    metrics['usage']=[rows('SELECT env_id,sum('+field+') FROM '+table+' GROUP BY env_id') for field,table in [('octet_length(body::text)','wcf_documents'),('size_bytes','wcf_files')]]
    metrics['journals']=len(list((root/'data'/'task-results').glob('*.result')))
    metrics['physical']={}
    for env,name in names.items():
        folder=root/'data'/'storage'/env/'objects'
        parts=root/'data'/'relay-parts'/env
        def total(folder):
            n=0
            for f in folder.rglob('*'):
                try:
                    if f.is_file() and not f.is_symlink():n+=f.stat().st_size
                except FileNotFoundError:pass
            return n
        metrics['physical'][name]=[total(folder),total(parts)]
    metrics['audit']=rows('SELECT env_id,outcome,count(*) FROM wcp_operation_audit GROUP BY env_id,outcome')
    metrics['calls']=rows('SELECT env_id,status,count(*) FROM wcp_function_logs GROUP BY env_id,status')
    errors=collections.Counter()
    for path in (root/'application-logs').glob('app-*.ndjson'):
        for line in path.read_text().splitlines():
            if not line.endswith('}'):continue
            msg=json.loads(line).get('message','')
            m=re.search(r'internal error: POST (/[a-zA-Z/._-]+)',msg)
            if '40001' in msg:errors['40001 '+(m[1] if m else 'other')]+=1
            elif 'unresolved audit' in msg:errors['audit']+=1
            elif 'could not serialize' in msg:errors['serialize']+=1
            elif 'internal error' in msg:errors['internal']+=1
    metrics['errors']=errors
    queue=[]
    scheduled=collections.Counter()
    for line in (root/'server.log').read_text().splitlines():
        if 'scheduled dispatch failed' in line and 'job=vxcloud-tasks:' in line:
            scheduled['busy' if 'no_available_lane' in line else 'failed']+=1
        if '[http.observation]' in line and line.endswith('}'):
            x=json.loads(line.split('[http.observation] ')[1])
            if x['status']=='502':queue.append([int(x['at_unix']),float(x['queue_ms']),float(x['vjsx_ms'])])
    metrics['queue']=queue
    metrics['scheduled']=scheduled
    with (out/'metrics.jsonl').open('a') as f:print(json.dumps(metrics,separators=(',',':')),file=f)
if __name__=='__main__':
    while root.exists() and time.time()*1000 < start['at']+start['duration']+45000:
        try:capture()
        except Exception as e:print(type(e).__name__,flush=True)
        time.sleep(10)
