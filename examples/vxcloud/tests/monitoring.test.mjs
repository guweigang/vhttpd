import test from 'node:test';
import assert from 'node:assert/strict';
import {admit,budgetSnapshot,health} from '../lib/monitoring.mjs';

const config={callsPerMinute:2,eventBytesPerMinute:10,alertErrors:3,slowMs:1000};
const clock=()=>61000;
function store(){
  const rows=new Map();
  return {rows,async query(sql,[p,e,minute_ms,calls,event_bytes,revision,expected]){
    const key=p+'/'+e, row=rows.get(key);
    if(sql.startsWith('SELECT'))return {rows:row?[row]:[]};
    if(row?.revision!==expected)return {rows:[]};
    rows.set(key,{minute_ms,calls,event_bytes,revision});
    return {rows:[{revision}]};
  }};
}

test('simultaneous admissions, isolated environments and window rollover',async()=>{
  const db=store();
  const consume=(size=4,keys=['p','e'],time=clock)=>admit(db,keys,size,config,time);
  const results=await Promise.allSettled(Array.from({length:12},()=>consume()));
  assert.equal(results.filter(r=>r.status==='fulfilled').length,2);
  for(const r of results.filter(r=>r.status==='rejected'))assert.equal(r.reason.code,'CALL_QUOTA_EXCEEDED');
  await consume(10,['p','other']);
  await consume(10,['other','e']);
  await assert.rejects(consume(1,['other','e']),{code:'EVENT_QUOTA_EXCEEDED'});
  assert.equal(db.rows.get('other/e').calls,'1');
  assert.equal(budgetSnapshot(db.rows.get('p/e'),config,120000).calls,0);
  await consume(10,['p','e'],()=>120000);
  await assert.rejects(consume(),{status:503});
});

test('disabled has no database calls, unknown writes fail closed without replay',async()=>{
  let hits=0;
  const db={query:async sql=>{
    if(sql.startsWith('SELECT'))return {rows:[]};
    hits++;throw Error('connection lost');
  }};
  await admit(db,['p','e'],1,{});
  assert.equal(hits,0);
  await assert.rejects(admit(db,['p','e'],1,config),{code:'QUOTA_UNAVAILABLE'});
  assert.equal(hits,1);
});

test('alerts roll off, counters remain scoped',async()=>{
  const db=store();
  await admit(db,['p','e'],8,config,clock);
  const query=db.query.bind(db);
  let errors=3;
  db.query=(sql,args)=>{
    if(sql.includes('wcp_function_budget'))return query(sql,args);
    if(sql.includes('wcp_tasks'))assert.deepEqual(args,['p','e']);
    else assert.equal(args[0],'e');
    return {rows:[{total:sql.includes('status>=500')?errors:0}]};
  };
  const read=now=>health(db,{project_id:'p',env_id:'e'},config,now);
  assert.deepEqual((await read(clock())).alerts.map(a=>a.code),['event_bytes','errors']);
  errors=2;
  assert.deepEqual((await read(420000)).alerts,[]);
});

test('console drops late tenant responses and stops polling on exit',async()=>{
  const {runInNewContext}=await import('node:vm');
  const {readFileSync}=await import('node:fs');
  const nodes=new Map(),timers=new Set(),pending=new Map();
  function element(){
    return {children:[],replaceChildren(){this.children=[]},reset(){},setAttribute(){},
      querySelectorAll:()=>[],classList:{toggle(){},add(){},remove(){}},
      prepend(n){this.children.unshift(n)},append(n){this.children.push(n)}};
  }
  const $=key=>{
    if(!nodes.has(key))nodes.set(key,element());
    return nodes.get(key);
  };
  const notifications=[];
  class Notification {
    static async requestPermission(){return 'granted'}
    constructor(title,options){notifications.push(this);this.options=options}
    close(){this.closed=true}
  }
  const context={$,Notification,isSecureContext:true,alertsModule:await import('../console/alerts.mjs'),state:{environments:['a','b'].map(env_id=>({env_id}))},
    history:{replaceState(){}},document:{hidden:false,createElement:element},
    formatBytes:String,fmtTime:String,
    api:(path,method,body)=>new Promise(resolve=>{
      if(path.endsWith('/health'))pending.set(body.env_id,resolve);
    }),
    setTimeout(fn,ms){assert.equal(ms,30000);timers.add(fn);return fn},
    clearTimeout(fn){timers.delete(fn)}
  };
  runInNewContext(readFileSync(new URL('../console/resources.js',import.meta.url),'utf8')
    .replace("import('/alerts.mjs?v=1')","Promise.resolve(alertsModule)")+
    '\nfunction switchTab(){leaveResources();return true} gridReady = new Promise(()=>{});',context);
  context.openResources('a',false,true);
  context.openResources('b',false,true);
  const respond=async (id,calls,alerts=[])=>{
    pending.get(id)({budget:{calls,calls_limit:100,event_bytes:0,event_bytes_limit:0,reset_ms:60000},alerts,now:123});
    await new Promise(resolve=>setImmediate(resolve));
  };
  await respond('b',22);
  await respond('a',11);
  assert.ok($("resHealth").children.length,$("resHealth").textContent);
  assert.match($('resHealth').children[0].textContent,/22 \/ 100/);
  assert.equal(timers.size,1);
  assert.equal(notifications.length,0);
  await $('resNotify').onclick();
  await respond('b',99,[{code:'calls',level:'warning',value:99,threshold:80}]);
  assert.equal(notifications[0].options.tag,'vxcloud-b');
  assert.match(notifications[0].options.body,/预警/);
  context.document.hidden=true;
  const tick=[...timers][0]();
  await respond('b',0);
  await tick;
  assert.match(notifications[1].options.body,/恢复/);
  context.leaveResources();
  assert.ok(notifications.every(n=>n.closed));
  assert.equal(timers.size,0);
  assert.equal($('resHealth').children.length,0);
});

test('notification transitions are isolated and deduplicated',async()=>{
  const {alertChanges}=await import('../console/alerts.mjs');
  const first=alertChanges(),other=alertChanges();
  const alert={code:'database_bytes',level:'warning',value:85};
  assert.deepEqual(first([alert]),[{code:'database_bytes',level:'warning'}]);
  assert.deepEqual(first([{...alert,value:86}]),[]);
  assert.deepEqual(other([]),[]);
  assert.equal(first([{...alert,level:'error'}])[0].level,'error');
  assert.deepEqual(first([]),[{code:'database_bytes',level:'resolved'}]);
  assert.deepEqual(first([]),[]);
});

test('capacity checks fail closed and allow reductions above a lowered limit',async()=>{
  const {beginCapacity}=await import('../lib/cloud/capacity.mjs');
  for(const kind of ['storage','database']){
    let bytes=110;
    const tx={async query(sql,params){
      assert.deepEqual(params.slice(0,2),['p','e']);
      if(sql.startsWith('INSERT'))return {rows:[{revision:params[3]}]};
      return {rows:[{bytes}]};
    }};
    const verify=await beginCapacity(tx,['p','e'],kind,100);
    bytes=105;await verify();
    bytes=111;await assert.rejects(verify(),{code:kind.toUpperCase()+'_CAPACITY_EXCEEDED'});
    bytes=undefined;await assert.rejects(verify(),{code:'CAPACITY_UNAVAILABLE'});
    assert.equal(await beginCapacity(null,['p','e'],kind,0),undefined);
  }
});
