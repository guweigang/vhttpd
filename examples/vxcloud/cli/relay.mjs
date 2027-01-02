import WebSocket from 'ws';
import {randomUUID} from 'node:crypto';

export async function connect(url, token, onRequest) {
  const target = new URL(url);
  if (target.username || target.password || target.search || target.hash ||
      !(target.protocol === 'wss:' || (target.protocol === 'ws:' && target.hostname === '127.0.0.1'))) {
    throw Error('Relay 需要 wss，只有 127.0.0.1 允许 ws');
  }
  if (!token) throw Error('请设置 VXCLOUD_TOKEN 为 Workbench PAT');
  const authorization = 'Bearer ' + token;
  const ws = new WebSocket(target, {headers:{authorization}, handshakeTimeout:10000, perMessageDeflate:false});
  const pending = new Map();
  const closed = new Promise(resolve => ws.once('close', () => {
    for (const cb of pending.values()) cb(Error('Relay 已断开，未完成请求的结果未知'));
    resolve();
  }));
  ws.on('error', () => ws.terminate());
  function send(frame) {
    if (ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify({version:1,...frame}));
  }
  function wait(id) {
    return new Promise((resolve,reject) => {
      const timer = setTimeout(() => pending.get(id)(Error('Relay 超时，结果未知')),20000);
      pending.set(id,(err,res) => {
        clearTimeout(timer);
        pending.delete(id);
        if (err) reject(err);
        else resolve(res);
      });
    });
  }
  ws.on('message', async bytes => {
    try {
      const frame = JSON.parse(bytes.toString());
      if (pending.has('hello')) {
        pending.get('hello')(frame.kind === 'hello_ack' ? null : Error('Relay 鉴权失败'));
        return;
      }
      if (frame.kind === 'ping') return send({kind:'pong',id:frame.id});
      const id = frame.metadata?.response_to || frame.id.replace(/^relay-response:/,'');
      if (pending.has(id)) return pending.get(id)(null,frame);
      if (frame.route !== 'debug/http' || frame.kind !== 'open' || !onRequest) return;
      const {status,body} = await onRequest(frame);
      send({kind:'data',exchange_kind:'response',id:'relay-response:'+frame.id,
        route:'',channel_id:frame.channel_id,trace_id:frame.trace_id,request_id:frame.request_id,
        metadata:{response_to:frame.id,status:String(status),relay_id:'workbench'},
        headers:{'content-type':'application/json','x-vhttpd-execution':'local'},body});
    } catch { ws.terminate(); }
  });
  const hello = wait('hello');
  ws.once('open', () => send({kind:'hello',id:randomUUID(),headers:{authorization},
    metadata:{node_id:'vxcloud-'+randomUUID(),relay_id:'workbench',mode:'agent',carrier:'websocket',max_channels:'16'}}));
  try { await hello; } catch (err) { ws.terminate(); throw err; }
  async function once(route,payload) {
    if (ws.readyState !== WebSocket.OPEN) throw Error('Relay 已断开');
    const id = randomUUID();
    const reply = wait(id);
    send({kind:'open',id,request_id:id,trace_id:id,channel_id:id,route,
      metadata:{relay_id:'workbench'},headers:{'content-type':'application/json'},body:JSON.stringify(payload)});
    const frame = await reply;
    const status = Number(frame.metadata?.status || 200);
    let body;
    try { body = JSON.parse(frame.body); }
    catch {
      // Only the native executor admission error proves finish never ran.
      // An application 502, disconnected socket or timeout has no such guarantee.
      const notStarted=frame.exchange_kind==='error' && frame.metadata?.action==='failed'
        && frame.metadata.error_class==='relay_http_handler_failed'
        && frame.body==='inproc_vjsx_executor_no_available_lane';
      throw Object.assign(Error(route+' HTTP '+status),{status,notStarted});
    }
    if (status !== 200 || frame.exchange_kind === 'error') {
      const code = body?.error?.code || 'FAILED';
      throw Object.assign(Error(route+' HTTP '+status+' '+code),{code});
    }
    return body;
  }
  async function rpc(route,payload={}) {
    const op=payload?.operation;
    const transfer=route==='workbench/remote/debug.resource' && op?.type==='transfer';
    const safe=transfer && ['part','read','status','download'].includes(op.action);
    for(let attempt=0;;attempt++){
      try {return await once(route,payload);}
      catch(error){
        const rejected=transfer && op.action==='finish' && error.notStarted;
        if(!(safe || rejected) || error.status!==502 || attempt>=2)throw error;
        await new Promise(resolve=>setTimeout(resolve,50*(attempt+1)+Math.random()*75));
      }
    }
  }
  return {rpc,closed,close:()=>ws.close()};
}
