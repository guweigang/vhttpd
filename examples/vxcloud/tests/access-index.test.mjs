import assert from 'node:assert/strict';
import {collectionAccess} from '../lib/collection-access.mjs';
import {createDatabase,documentSearch} from '../lib/cloud/database.mjs';
import {databaseOperation} from '../lib/cloud/proxy.mjs';

const policy=await collectionAccess({query:async(sql,params)=>{
  assert.deepEqual(params,['project','dev']);
  assert.match(sql,/project_id=\$1 AND env_id=\$2/);
  return {rows:[{collection_name:'orders',access_mode:'read'},{collection_name:'secret',access_mode:'deny'}]};
}},'project','dev',{databaseTimeoutMs:500});
const calls=[];
const scope={appId:'project',env:'dev',collectionAccess:policy,query:async(sql,params)=>{
  calls.push({sql,params});
  return {rows:[]};
},transaction:callback=>callback({...scope,inTransaction:true})};
const db=createDatabase(scope);
const denied={code:'COLLECTION_FORBIDDEN'};
for(const method of ['get','count']) await assert.rejects(db.collection('secret')[method](),denied);
for(const method of ['add','set','update','remove']){
  const orders=db.collection('orders');
  await assert.rejects((method==='add'?orders:orders.doc('one'))[method]({data:{total:1}}),denied);
}
await assert.rejects(db.runTransaction(tx=>tx.collection('orders').doc('one').remove()),denied);
await assert.rejects(databaseOperation(db,[['collection','secret'],['get']]),denied);
assert.equal(calls.length,0);
await db.collection('orders').where({_id:'one'}).get();
assert.match(calls[0].sql,/doc_id = \$4/);
assert.deepEqual(calls[0].params.slice(0,4),['project','dev','orders','one']);
const params=['project','dev','orders',''];
assert.equal(documentSearch(params,{field:'_id',op:'eq',value:'other'}),' AND doc_id = $5');
assert.equal(params[4],'other');
assert.match(documentSearch([],{field:'customer._id',op:'eq',value:'other'}),/#>/);
assert.equal(policy('unknown'),'write');
console.log('PASS tenant collection modes, transaction and proxy guards, partitioned ID search');

// Exercise the actual Studio adapter with a minimal DOM and a mock transport.
const {readFileSync}=await import('node:fs');
const {runInNewContext}=await import('node:vm');
const ui={},requests=[];
const $=id=>ui[id]??={classList:{toggle(){},remove(){},add(){}},reset(){},selectedOptions:[{textContent:'读写'}]};
const context={$,history:{replaceState(){}},state:{environments:[{env_id:'dev'}]},
  switchTab:()=>true,openModal(){},closeModal(){},toast(){},
  api:async(path,method,body)=>{
    requests.push([path,body]);
    if(path.endsWith('/access')) return {mode:'write',revision:'r1'};
    return {items:[]};
  }};
runInNewContext(readFileSync(new URL('../console/resources.js',import.meta.url),'utf8')+
  "\ngridReady=Promise.resolve({});openResources('dev',false);",context);
$('resAccess').onclick();
$('accessName').value='orders';
await $('accessLoad').onclick();
$('accessMode').value='deny';
$('accessMode').onchange();
await $('accessSave').onclick();
assert.deepEqual(JSON.parse(JSON.stringify(requests.find(([p])=>p.endsWith('/access-set'))[1])),
  {collection:'orders',mode:'deny',revision:'r1',env_id:'dev'});
console.log('PASS Studio collection dialog binds environment and revision');
