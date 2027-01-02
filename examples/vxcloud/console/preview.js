async function sealPreviewKey(file,scope,{stamp,spki,aad}){
  if(!window.isSecureContext||!crypto.subtle)throw Error('请从本机回环地址或 HTTPS 打开控制台');
  if(file.name!=='private.'+scope.appid+'.key'||!file.size||file.size>16384)
    throw Error('请选择 private.'+scope.appid+'.key');
  if(aad!==JSON.stringify(['vx-ci-import-v1',scope.owner,scope.project,scope.env,scope.appid,stamp]))
    throw Error('密钥目标已变化，请重新连接');
  const pub=await crypto.subtle.importKey('spki',Uint8Array.from(atob(spki),c=>c.charCodeAt(0)),
    {name:'RSA-OAEP',hash:'SHA-256'},false,['wrapKey']);
  const aes=await crypto.subtle.generateKey({name:'AES-GCM',length:256},true,['encrypt']);
  const iv=crypto.getRandomValues(new Uint8Array(12));
  const encode=b=>btoa(String.fromCharCode(...new Uint8Array(b)));
  const wrapped=await crypto.subtle.wrapKey('raw',aes,pub,{name:'RSA-OAEP'});
  const bytes=new Uint8Array(await file.arrayBuffer());
  try{
    const box=await crypto.subtle.encrypt({name:'AES-GCM',iv,additionalData:new TextEncoder().encode(aad)},aes,bytes);
    return {stamp,iv:encode(iv),wrapped:encode(wrapped),box:encode(box)};
  }finally{bytes.fill(0)}
}
let leavePreview;
function openPreview(envId,cloud=!/^ws:\/\/127\.0\.0\.1:/.test(state.relayURL)){
  const env=state.environments.find(e=>e.env_id===envId&&e.env_name==='dev');
  if(!env)return;
  openModal('真机预览 · '+env.project_name+' / dev',`
    <div id="pv">
      <div class="pv-row"><strong>${cloud?'云端 · miniprogram-ci':'本地 Workbench'}</strong>
        <button class="btn ghost sm" id="pvSwitch">${cloud?'切换到本地 Workbench':'切换到云端'}</button><span id="pvLink" role="status" class="badge warn">尚未连接</span>
        <label ${cloud?"hidden":""}>控制端口 <input id="pvPort" type="number" min="1024" max="65534" value="21460" style="width:96px"></label>
        <button class="btn sm" id="pvConnect">${cloud?"刷新":"连接本机"}</button></div>
      <div ${cloud?'':'hidden'}>
        <div class="pv-row"><span class="badge" id="pvSource">检查源码…</span><span id="pvKey"></span>
          <button class="btn ghost sm" id="pvDiscard" hidden>删除云端副本</button></div>
        <details id="pvGuide"><summary>同步源码与配置上传密钥</summary>
          <p>在项目或 CI 流水线中构建 npm，使用具备 deploy 权限的 Workbench 令牌。先预检文件列表，确认小程序目录没有服务端凭据，再执行第二条命令。更换源码会结束原联调。</p>
          <pre id="pvSync"></pre><p>请管理员通过构建服务密钥库导入该 AppID 的代码上传密钥，并配置出口 IP 白名单。请勿将密钥放进源码或环境变量。</p>
          <pre id="pvScope"></pre>
        </details>
      </div>
      <details id="pvHelp" ${cloud?'hidden':'open'}><summary>在小程序项目根目录启动 CLI</summary>
        <p>安装并构建 @vman/vxcloud，使用开发者工具出码时请先登录。在终端设置 VXCLOUD_TOKEN，需具备 envs、logs、takeover 权限。</p>
        <pre id="pvCmd"></pre><button class="btn ghost sm" id="pvCopy">复制启动命令</button>
        <p class="muted">手机与电脑需同一局域网。浏览器如询问本地网络访问，请仅对可信控制台放行。多网卡可追加 --host 指定局域网 IP。</p>
      </details>
      <div id="pvCI" hidden>
        <div class="pv-row">
          <label>出码方式 <select id="pvEngine"><option value="ide">微信开发者工具</option><option value="ci">miniprogram-ci</option></select></label>
          <span id="pvLocalKey"></span>
          <input hidden type="file" id="pvFile" accept=".key">
          <button class="btn ghost sm" id="pvImport">配置上传密钥</button>
          <button class="btn ghost sm" id="pvRemove" hidden>删除密钥</button>
        </div>
        <small id="pvNote" class="muted"></small>
      </div>
      <p id="pvError"  role="alert"></p>
      <section id="pvPanel" hidden>
        <div class="pv-grid">
          <div style="text-align:center">
            <div id="pvCode"><span id="pvHint">等待生成预览码</span><img hidden alt="微信开发版扫码预览" width="208" height="208"></div>
            <button class="btn" id="pvBuild">生成预览码</button>
          </div>
          <div>
            <div class="pv-row"><strong id="pvTime"></strong><button id="pvRenew" class="btn ghost sm">续期 30 分钟</button>
              <button class="btn ghost sm" id="pvStop">停止联调</button></div>
            ${['A','B'].map(slot=>`<div class="pv-slot"><div class="pv-row"><strong>设备 ${slot}</strong>
              <code id="pvPin${slot}"></code><button class="btn ghost sm" id="pvRotate${slot}">刷新配对码</button></div>
              <div class="muted" id="pvDevice${slot}"></div></div>`).join('')}
            <small class="muted">一次性配对码 10 分钟有效。刷新只断开对应设备。联调最长 4 小时，关闭窗口后仍继续。</small>
          </div>
        </div>
        <div class="pv-row"><strong>设备实时日志</strong><select id="pvFilter" aria-label="筛选设备">
          <option value="">全部</option><option>A</option><option>B</option></select>
          <button class="btn ghost sm" id="pvPause">暂停滚动</button><small class="muted">每秒更新 · 最近 200 条</small></div>
        <pre id="pvLogs"></pre>
      </section>
    </div>`,{wide:true});
  const el=id=>document.getElementById('pv'+id);
  const panel=el('Panel'), img=el('Code').querySelector('img');
  let runId='',revision='';
  el('Switch').onclick=()=>openPreview(envId,!cloud);
  el('Discard').onclick=()=>{if(confirm('删除当前开发环境的云端源码副本并停止联调？'))run('discard')};
  el('Sync').textContent='vxcloud preview-source --env '+envId+'\nvxcloud preview-source --env '+envId+' --apply';
  let timer,dead=false,key='',keyAt=0,logs=[],cursor=0,version=-1,phase='',busy=false,paused=false,queued;
  leavePreview=()=>{dead=true;clearTimeout(timer);key='';logs=[];img.removeAttribute('src')};
  function port(){
    const value=el('Port').valueAsNumber;
    if(Number.isInteger(value)&&value>=1024&&value<=65534)return value;
    throw Error('控制端口应为 1024 至 65534');
  }
  function help(){
    const relay=state.relayURL.replaceAll("'","'\\''");
    el('Cmd').textContent=el('Port').validity.valid&&el('Port').value?
      "export VXCLOUD_RELAY_URL='"+relay+"'\nvxcloud preview --env "+envId+" --console "+location.origin+" --port "+port():'请输入有效端口';
  }
  help();
  el('Port').oninput=help;
  el('Copy').onclick=()=>copyText(el('Cmd').textContent,'命令');
  async function local(action,fields={}){
    const res=await fetch('http://127.0.0.1:'+port()+'/preview',{method:'POST',cache:'no-store',credentials:'omit',
      redirect:'error',headers:{'Content-Type':'application/json'},signal:AbortSignal.timeout(10000),
      body:JSON.stringify({env_id:envId,action,...fields})});
    if(dead)throw Error();
    if(!res.ok)throw Error(res.status===403?'本机环境不匹配或已到期':res.status===401?'授权已过期，请重新连接':'操作失败，请检查本机及 Relay 权限');
    return res.json();
  }
  function renderLogs(){
    if(paused)return;
    const slot=el('Filter').value;
    el('Logs').textContent=logs.filter(l=>!slot||l.slot===slot).reverse().map(l=>
      [new Date(l.time).toLocaleTimeString('zh-CN',{hour12:false}),l.slot,l.status,l.action,l.requestId].join('  ')).join('\n')||'等待设备请求…';
  }
  let ci;
  function engine(){
    if(!ci)return;
    const useCI=el('Engine').value==='ci';
    el('Build').disabled=phase==='building'||(useCI&&(!ci.configured||!ci.installed));
    el('Engine').disabled=el('Import').disabled=el('Remove').disabled=['pending','building'].includes(phase);
    el('Note').textContent=!useCI?'使用已登录的开发者工具，无需上传密钥。':
      !ci.installed?'请在 CLI 中安装 miniprogram-ci 并重新启动本地预览。':
      '请选择微信公众平台下载的 private.'+ci.scope.appid+'.key。密钥在本机加密保存，仅用于当前开发环境。请确认出口 IP 白名单。';
  }
  el('Engine').onchange=engine;
  el('Import').onclick=()=>el('File').click();
  el('File').onchange=()=>{
    const file=el('File').files[0];el('File').value='';
    if(file&&confirm('为 '+ci.scope.appid+' 加密保存本机上传密钥并重置两台设备配对？'))run('keyImport',null,file);
  };
  el('Remove').onclick=()=>{
    if(confirm('删除 '+ci.scope.appid+' 在当前环境的本机密钥并重置两台设备配对？'))run('keyRemove');
  };
  function render(data){
    if(data.stopped){disconnect('已停止');return}
    phase=data.phase;
    if(cloud){
      if(runId!==data.run){
        logs=[];paused=false;el('Pause').textContent='暂停滚动';img.removeAttribute('src');
        for(const slot of ['A','B']){
          el('Pin'+slot).textContent='';el('Device'+slot).textContent='';
        }
      }
      runId=data.run;revision=data.source?.revision||'';
      el('Source').textContent=revision?'源码版本 '+revision.slice(0,12):'未同步源码';
      el('Key').textContent=data.configured?'上传密钥已配置':'缺少上传密钥';
      el('Scope').textContent=[data.scope.owner,data.scope.project,data.scope.env,data.scope.appid].join(' ');
      el('Discard').hidden=!revision;
      el('Stop').disabled=!runId;
      for(const slot of ['A','B'])el('Rotate'+slot).disabled=!runId;
      el('Connect').disabled=false;
    }
    el('Time').textContent=cloud&&!runId?'尚未开始联调':'联调剩余 '+Math.ceil((data.end-data.now)/60000)+' 分钟';
    el('Renew').disabled=!data.end||data.end>=data.limit;
    el('Build').disabled=phase==='building'||(cloud&&(!revision||!data.configured));
    el('Build').textContent=({ready:'重新生成',pending:'已确认，查看结果',building:'正在生成…'})[phase]||'生成预览码';
    if(!cloud&&data.ci){
      ci=data.ci;
      el('CI').hidden=false;
      el('LocalKey').textContent=ci.scope.appid+(ci.configured?' · 已加密保存':' · 未配置上传密钥');
      el('Import').textContent=ci.configured?'更换上传密钥':'配置上传密钥';
      el('Remove').hidden=!ci.configured;
      engine();
    }
    el('Hint').textContent=({pending:'请在微信开发者工具确认',building:'正在打包开发副本…',failed:data.message})[phase]||'等待生成预览码';
    if(data.image&&/^data:image\/(jpeg|png);base64,/.test(data.image))img.src=data.image;
    img.hidden=phase!=='ready';el('Hint').hidden=!img.hidden;
    for(const d of data.devices){
      el('Pin'+d.slot).textContent=d.code|| (d.paired?'已配对':'请刷新');
      el('Device'+d.slot).textContent=d.paired?d.platform+' · 最近请求 '+new Date(d.last).toLocaleTimeString():
        d.code?'配对码剩余 '+Math.ceil((d.deadline-data.now)/1000)+' 秒':'配对码已使用或过期';
    }
    logs=logs.concat(data.events).slice(-200);cursor=data.cursor;version=data.version;
    renderLogs();
  }
  function disconnect(msg){
    el('CI').hidden=true;clearTimeout(timer);key='';version=-1;cursor=0;logs=[];img.removeAttribute('src');
    el('Logs').textContent='';panel.hidden=true;el('Port').disabled=false;
    el('Link').textContent=msg;el('Link').className='badge warn';el('Connect').disabled=false;
  }
  async function run(action='status',slot,file){
    if(dead)return;
    if(busy){
      if(action!=='status'&&!queued)queued=[action,slot,file];
      return;
    }
    busy=true;clearTimeout(timer);el('Connect').disabled=el('Port').disabled=true;
    try{
      if(!cloud&&(!key||Date.now()-keyAt>30000)){
        const {challenge}=await local('challenge');
        const grant=await api('/api/console/preview/grant','POST',{env_id:envId,origin:location.origin,challenge});
        if(dead)return;
        key=(await local('connect',{challenge,...grant})).key;
        keyAt=Date.now();
      }
      if(dead)return;
      let fields={};
      if(!cloud&&['keyImport','keyRemove'].includes(action)){
        const ch=await local('keyChallenge',{key});
        if(dead)return;
        fields=file?await sealPreviewKey(file,ci.scope,ch):{stamp:ch.stamp};
        if(dead)return;
      }
      const data=cloud?await api('/api/console/preview/cloud','POST',
        {action,slot,env_id:envId,cursor,version,revision,run:runId}):await local(action,{slot,key,cursor,version,engine:el('Engine').value,...fields});
      if(dead)return;
      if(action==='keyImport')el('Engine').value='ci';
      if(action==='keyRemove')el('Engine').value='ide';
      el('Help').open=false;el('Link').textContent='已连接';el('Link').className='badge';
      el('Error').textContent='';panel.hidden=false;render(data);
      if(cloud?runId:key)timer=setTimeout(()=>run(),1000);
    }catch(e){
      if(dead)return;
      disconnect('已断开');
      if(cloud){
        el('Error').textContent=({PREVIEW_DISABLED:'服务器尚未启用云端预览',PREVIEW_UNAVAILABLE:'构建服务暂不可用',
          PREVIEW_BUSY:'有构建正在执行，请稍后刷新',PREVIEW_APPID_REQUIRED:'请先在开发环境配置真实微信 AppID 和登录凭据',
          PREVIEW_SOURCE_CHANGED:'源码已更新，请刷新后确认版本',PREVIEW_STALE_SESSION:'联调会话已变化，请刷新'})[e.code]||e.message;
        return;
      }
      el('Error').textContent=e instanceof TypeError?'无法连接本机，请检查 CLI、控制端口及浏览器权限。':e.message;
    }finally{
      busy=false;
      if(queued&&(cloud||key)&&!dead){
        const next=queued;queued=null;
        run(...next);
      }else queued=null;
    }
  }
  el('Connect').onclick=()=>run();
  if(cloud)run();
  el('Build').onclick=()=>{
    if(phase==='pending')return run('confirm');
    if(confirm('将当前小程序开发副本发送到微信预览服务。请确认源码不含服务端密钥。继续生成？'))run('generate');
  };
  el('Renew').onclick=()=>run('renew');
  el('Stop').onclick=()=>{if(confirm('停止本次联调并断开所有设备？'))run('stop')};
  for(const slot of ['A','B'])el('Rotate'+slot).onclick=()=>{
    if(confirm('刷新设备 '+slot+' 的配对码并撤销原会话？'))run('rotate',slot);
  };
  el('Filter').onchange=renderLogs;
  el('Pause').onclick=()=>{paused=!paused;el('Pause').textContent=paused?'继续滚动':'暂停滚动';renderLogs()};
}
