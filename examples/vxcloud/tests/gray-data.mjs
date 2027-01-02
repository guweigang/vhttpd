// Validate phone-created data through independent logins and owner exports.
// Do not print documents, identifiers, location, payment details or health data.
import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {once} from 'node:events';
import {createRequire} from 'node:module';
const WebSocket=createRequire(new URL('../cli/package.json',import.meta.url))('ws');

export async function verifyGrayData({entries,api,read,digest}){
  const {bodytest:b,meetup:m}=entries;
  assert.notEqual(b.d.env,m.d.env);
  assert.notEqual(b.d.project,m.d.project);
  async function added(entry,collection){
    const snapshot=JSON.parse(read('snapshots/'+entry.name+'.json'));
    assert(digest(snapshot)===entry.d.imported.hash);
    const ids=new Set((snapshot[collection]||[]).map(r=>r._id));
    return Object.values(await entry.exported(collection)).filter(r=>!ids.has(r._id));
  }
  const host=await b.login('host'),guest=await b.login('guest');
  const records=async (action,payload={},token=host)=>{
    const result=await b.call(token,'familyRecords',{action,payload,miniProgramEnvVersion:'develop'});
    assert(result.ok,action);
    return result;
  };
  const account='local_bodytest_host';
  const access=await records('getAccess');
  assert(access.premium);
  for(const miniProgramEnvVersion of ['trial','release']){
    const result=await b.call(host,'familyRecords',{action:'getAccess',miniProgramEnvVersion});
    assert(result.ok&&result.premium===false,'sandbox entitlement crossed build boundary');
  }
  const orders=(await added(b,'virtual_pay_orders')).filter(o=>o.openid===account);
  const membership=(await added(b,'training_entitlements')).find(e=>e.openid===account&&e._id.startsWith('sandbox_member_'));
  assert(membership&&Date.parse(membership.expiresAt)>Date.now(),'membership inactive');
  assert(orders.length&&orders.every(o=>o.paymentMode==='free_test'&&o.paidFee===0&&o.paymentEnvironment==='sandbox'&&o.delivered));
  assert(orders.some(o=>o._id===membership.lastOrderId));
  assert(!(await records('getAccess',{},guest)).premium);
  assert(!(await records('getRecoveryStatus',{},guest)).hasCloudFamilyData);
  assert((await records('getRecoveryStatus')).hasCloudFamilyData);
  console.log('PASS Bodytest sandbox entitlement, free orders',orders.length,'guest isolated');
  const owner=createHash('sha256').update(account).digest('hex').slice(0,32);
  const items=(await added(b,'family_record_items_v2')).filter(r=>r.ownerKey===owner&&!r.deleted);
  const recovered=new Map();
  let cursor=0,generation;
  for(;;){
    const {delta}=await records('getRecoveryPage',{cursor});
    generation??=delta.generation;
    assert(generation===delta.generation&&delta.cursor>=cursor);
    for(const [kind,rows] of Object.entries(delta.changes)){
      for(const r of rows)recovered.set(kind+'/'+r.id,r);
    }
    assert(!delta.hasMore||delta.cursor>cursor);
    cursor=delta.cursor;
    if(!delta.hasMore)break;
  }
  const active=items.filter(r=>r.generation===generation);
  for(const item of active){
    const row=recovered.get(item.kind+'/'+item.recordId);
    assert(row&&digest(row)===digest(item.data),'recovery payload mismatch');
  }
  const tests=active.filter(r=>r.kind==='tests');
  assert(tests.length&&tests.every(r=>recovered.has('members/'+r.data.userId)),'missing linked assessment');
  const {delta}=await records('getRecoveryPage',{cursor});
  assert(!delta.hasMore&&delta.cursor===cursor&&[...Object.values(delta.changes),...Object.values(delta.deleted)].every(a=>!a.length));
  console.log('PASS Bodytest fresh recovery matches stored data',{members:active.filter(r=>r.kind==='members').length,tests:tests.length,cursor});
  const actor=await m.login('host'),other=await m.login('outsider');
  await m.call(host,'user',{$url:'getOpenId'},401);
  await b.call(actor,'getOpenId',{},401);
  console.log('PASS cross-tenant sessions refused in both directions');
  const meetings=(await added(m,'meetings')).filter(r=>r._openid==='local_meetup_host');
  const attendees=await added(m,'attendees');
  assert(meetings.length,'missing phone meeting');
  async function home(token){
    const result=await m.call(token,'meeting',{$url:'getHomeView',data:{isAll:true}});
    assert(result.success&&Array.isArray(result.data.meetings.confirmed));
    return result.data.meetings;
  }
  const mine=await home(actor),foreign=await home(other);
  for(const meeting of meetings){
    const meetingId=meeting._id;
    const participants=attendees.filter(a=>a.meeting_id===meetingId&&a._openid===meeting._openid);
    assert(participants.length===1&&participants[0].role==='host'&&['accepted','joined','voted'].includes(participants[0].status));
    if(meeting.status==='confirmed'){
      assert(mine.confirmed.some(row=>row._id===meetingId&&row.isParticipant),'missing on host home');
      if(meeting.is_private)assert(![...foreign.voting,...foreign.confirmed].some(row=>row._id===meetingId),'private meeting exposed');
      assert(meeting.location&&meeting.final_plan?.location,'missing confirmed location');
      assert(digest(meeting.location)===digest(meeting.final_plan.location),'final location differs');
      assert(Date.parse(meeting.meeting_time)===Date.parse(meeting.final_plan.time),'final time differs');
    }
    const data={meetingId,id:meetingId};
    for(const $url of ['getDetail','getTrackView']){
      const result=await m.call(actor,'meeting',{$url,data});
      assert(result.success&&result.data.meeting._id===meetingId,$url);
      assert(result.data.meeting.status===meeting.status);
      assert(result.data.meeting.is_private===meeting.is_private,'privacy flag differs');
      if(meeting.status==='confirmed'){
        assert(digest(result.data.meeting.final_plan)===digest(meeting.final_plan),'plan differs on readback');
      }
      if($url==='getTrackView')assert(result.data.attendees.some(a=>a._openid===meeting._openid));
      await m.call(other,'meeting',{$url,data},404);
    }
    const ticket=(token,status)=>api('/v1/'+m.d.env+'/realtime/ticket',{topic:'meeting',meetingId},token,null,status);
    await ticket(other,404);
    const grant=await ticket(actor,200);
    const ws=new WebSocket('ws://127.0.0.1:21341/realtime',{handshakeTimeout:5000});
    try{
      ws.once('open',()=>ws.send(JSON.stringify({type:'subscribe',ticket:grant.ticket})));
      const [raw]=await once(ws,'message',{signal:AbortSignal.timeout(8000)});
      assert(JSON.parse(raw).type==='subscribed');
    }finally{ws.close()}
    console.log('PASS Meetup detail, track, participant, WS subscription and outsider denial',{
      status:meeting.status,private:meeting.is_private,location:!!meeting.location
    });
  }
}
