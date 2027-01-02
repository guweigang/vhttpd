"""Aggregate the RC driver and observer samples without retaining tenant IDs."""
import collections, hashlib, json, math, pathlib, sys

def stats(values):
    if not values:return {}
    values=sorted(values)
    return {f'p{p}':values[math.ceil(len(values)*p/100)-1] for p in (50,95,100)}

def aggregate(folder):
    def read(name):
        f=folder/(name+'.jsonl')
        return [json.loads(l) for l in f.read_text().splitlines() if l.endswith('}')] if f.exists() else []
    data=read('samples')
    entries=read('metrics')
    start=next(x for x in data if x['op']=='start')
    now=entries[-1]
    physical=read('physical') or [r for r in entries if 'physical' in r]
    finish=next((x for x in data if x['op']=='end'),{})
    manifest=folder/'manifest'
    rows=manifest.read_text().splitlines()
    check=folder/'verified'
    portable=[rows[0].split()[0]+'  vhttpd',rows[1].split()[0]+'  pollyd',*rows[2:]]
    answer={'duration_s':start['duration']//1000,'lanes':start.get('lanes',2),
            'end_seen':bool(finish),'start_ms':start['at'],'observed_s':(now['at']-start['at'])//1000,
            'snapshot':hashlib.sha256(('\n'.join(portable)+'\n').encode()).hexdigest(),
            'verified':check.exists() and sum(x.endswith(': OK') for x in check.read_text().splitlines())==len(rows),
            'http_queue_502':len(now['queue']),'queue_ms':stats([q[1] for q in now['queue']]),
            'http_502_before_js':sum(q[2]==0 for q in now['queue']),
            'scheduled':(read('scheduled') or [now.get('scheduled',{})])[-1],
            'errors':now['errors'],'sample_rss_mib':stats([round(x['rss_kb']/1024) for x in entries])}
    calls=[r for r in data if r['op'] in ('business','identity')]
    files=[r for r in data if r['op']=='file']
    overlaps=lambda r:any(r['at']>=f['at']-f['ms'] and f['at']>=r['at']-r['ms'] for f in files)
    answer['foreground']={'total':len(calls),'failed':sum('error' in r for r in calls),
        'failed_overlapping_file':sum('error' in r and overlaps(r) for r in calls),
        'ok_ms':stats([r['ms'] for r in calls if 'error' not in r])}
    log=(folder/'run.log').read_text()
    answer['transfer']={'rounds':len(files),'success':sum('error' not in r for r in files),
        'upload_27':log.count('uploadFile 27/27'),'download_27':log.count('downloadFile 27/27'),
        'worker_timeout_lines':log.count('FUNCTION_TIMEOUT'),'debug_http500':log.count('debug.resource HTTP 500')}
    reconcile=folder/'reconcile.json'
    if reconcile.exists():answer['reconcile']=json.loads(reconcile.read_text())
    for name in ('bodytest','meetup'):
        events=[row for row in data if row['name']==name]
        tenant=answer[name]={}
        tenant['bundle']=next(r['digest'] for r in events if r['op']=='ready')
        for key in ('business','identity','file','capacity','burst','isolation','cron'):
            items=[r for r in events if r['op']==key]
            good=[r for r in items if 'error' not in r]
            tenant[key]={'ok':len(good),'total':len(items),'ms':stats([r['ms'] for r in good]),
                'errors':dict(collections.Counter(r['error'].strip() for r in items if 'error' in r))}
        tenant['contenders']=dict(collections.Counter(x for r in events if r['op']=='contenders' for x in r['outcomes']))
        tenant['file']['uploads_confirmed']=sum(r['op']=='uploaded' for r in events) or None
        tenant['file']['overflow_and_foreign_denied']=sum(r['op']=='storageDenied' for r in events) or None
        jobs=[r for r in now['jobs'] if r[0]==name and not r[7]]
        tenant['async']={'total':len(jobs),'states':dict(collections.Counter(r[2] for r in jobs)),
            'wait_ms':stats([int(r[4]) for r in jobs if int(r[3])]),
            'duplicate_attempts':sum(int(r[3])>1 for r in jobs)}
        cron=next(r for r in now['jobs'] if r[0]==name and r[7])
        tenant['cron_last']={'state':cron[2],'attempts':int(cron[3]),'last_error':cron[6]}
        tenant['cron_at_stop']=next(({'state':r['state'],'attempts':r['attempts']} for r in events if r['op']=='final'),None)
        tenant['audit']={r[1]:int(r[2]) for r in now['audit'] if r[0]==name}
        tenant['logical_peak_bytes']=[max([0]+[int(r[1]) for m in entries for r in m['usage'][i] if r[0]==name]) for i in [0,1]]
        if physical:
            tenant['object_and_part_bytes']=physical[-1]['physical'][name]
            tenant['physical_sample_s']=(physical[-1]['at']-start['at'])//1000
    return answer
if __name__=='__main__':
    print(json.dumps([aggregate(pathlib.Path(d)) for d in sys.argv[1:]],ensure_ascii=False,indent=2))
