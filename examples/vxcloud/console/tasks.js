// Shared console transport handles session changes and VMan step-up.
function openTasks(envId) {
  const env=state.environments.find(e=>e.env_id===envId);
  if (!env) return;
  openModal('后台任务 · '+env.project_name+' / '+env.env_name,`
    <div id="taskPanel">
      <p class="muted">使用独立任务身份运行。发布版本改变后任务将停止，请重新创建。时间按本机时区显示。</p>
      <details><summary>新建异步或定时任务</summary>
        <form id="taskForm">
          <div class="row">
            <label>云函数<input name="fn" required pattern="[A-Za-z][A-Za-z0-9_\\-]{0,63}" placeholder="例如 dailyReport"></label>
            <label>首次延迟（秒）<input name="delay" type="number" min="0" max="31536000" required value="0"></label>
            <label>间隔（秒）<input name="interval" type="number" min="0" max="31536000" required value="0"></label>
          </div>
          <div class="row">
            <label>Cron（可选，五段）<input name="cron" maxlength="128" placeholder="0 9 * * 1-5"></label>
            <label>UTC 偏移（分钟）<input name="offset" type="number" min="-720" max="840" value="480" required></label>
            <label>自动重试次数<input name="retries" type="number" min="0" max="5" required value="0"></label>
          </div>
          <p class="muted">Cron 按固定时区运行，480 表示北京时间。填写 Cron 时延迟和间隔须为 0。仅对可安全重复执行的函数开启重试。</p>
          <label>事件参数（JSON 对象）<textarea name="payload" rows="3">{}</textarea></label>
          <p class="muted">未填 Cron 且间隔为 0 时仅执行一次，周期任务最短 60 秒。首次延迟为 0 时进入待执行队列。</p>
          <button class="btn sm" type="submit">创建任务</button>
        </form>
      </details>
      <div role="alert" id="taskError"></div>
      <div class="row"><button class="btn ghost sm" id="taskRefresh">刷新</button>
        <button class="btn ghost sm" id="taskPrev">上一页</button><button class="btn ghost sm" id="taskNext">下一页</button>
        <button class="btn ghost sm" id="taskLogs">运行日志</button></div>
      <div style="overflow:auto" id="taskRows"></div>
    </div>`,{wide:true});
  const panel=$('taskPanel'),form=$('taskForm'),pages=[''];
  const labels={queued:'等待执行',running:'执行中',paused:'已暂停',done:'已完成',cancelled:'已取消',failed:'失败',unknown:'结果未知'};
  const actions={pause:'暂停',resume:'继续',cancel:'取消',retry:'重试'};
  const enabled={queued:['pause','cancel'],paused:['resume','cancel'],failed:['retry','cancel'],unknown:['cancel']};
  let next='',pendingKey;
  const call=(action,fields={})=>api('/api/console/tasks','POST',{env_id:envId,action,...fields});
  async function run(work){
    if(!panel.isConnected||panel.inert)return;
    panel.inert=true;
    $('taskError').textContent='';
    try{await work()}catch(e){
      if(panel.isConnected)$('taskError').textContent=({TASK_CHANGED:'任务状态已变化，请刷新。',RELEASE_CHANGED:'版本已变化，请重新创建。',
        INVALID_CRON:'请检查 Cron 表达式、时区和日期。',INVALID_TASK:'请核对函数名、时间范围和 JSON 参数。',FUNCTION_NOT_FOUND:'当前版本没有该云函数。'})[e.code]||e.message;
    }finally{panel.inert=false}
  }
  function plan(t){
    if(!t.cron_expr)return Number(t.interval_sec)?'每 '+Number(t.interval_sec)+' 秒':'单次';
    const offset=Number(t.utc_offset),minutes=Math.abs(offset);
    return escapeHtml(t.cron_expr)+' · UTC'+(offset<0?'-':'+')+String(Math.floor(minutes/60)).padStart(2,'0')+':'+String(minutes%60).padStart(2,'0');
  }
  async function refresh(){
    const data=await call('list',{cursor:pages[pages.length-1]});
    if(!panel.isConnected)return;
    next=data.next;
    $('taskPrev').disabled=pages.length===1;
    $('taskNext').disabled=!next;
    $('taskRows').innerHTML=data.items.length?`<table class="tbl"><thead><tr><th>函数与任务</th><th>状态</th><th>计划</th><th>执行记录</th><th>操作</th></tr></thead>
      <tbody>${data.items.map((t,i)=>`<tr>
        <td>${escapeHtml(t.function_name)}<br><small>${escapeHtml(t.task_id)}<br>${escapeHtml(t.release_id)}</small></td>
        <td>${labels[t.task_state]||'未知'}<br><small>${escapeHtml(t.last_error||'')}</small></td>
        <td>${plan(t)}<br>${t.task_state==='queued'?fmtTime(Number(t.due_ms)):''}</td>
        <td>${Number(t.attempts)} 次 · 重试 ${Number(t.retry_count)}/${Number(t.max_retries)}<br>
          ${Number(t.started_ms)?'等待 '+Number(t.wait_ms)+' ms · 执行 '+Number(t.duration_ms)+' ms<br>':''} ${fmtTime(Number(t.updated_ms))}<br>${t.last_request?`<button class="btn ghost sm" data-row="${i}" data-action="trace">追踪 ${escapeHtml(t.last_request)}</button>`:''}</td>
        <td>${(enabled[t.task_state]||[]).map(a=>`<button class="btn ghost sm" data-row="${i}" data-action="${a}">${actions[a]}</button>`).join('')}</td>
      </tr>`).join('')}</tbody></table>`:'<p class="muted">当前环境暂无后台任务。</p>';
    for(const button of $('taskRows').querySelectorAll('button')){
      const task=data.items[button.dataset.row],action=button.dataset.action;
      if(action==='trace'){
        button.onclick=()=>openLogsModal(envId,'',task.last_request);
        continue;
      }
      button.onclick=()=>run(async()=>{
        if(action==='retry'&&!confirm('上次执行可能已写入部分业务数据。确认已核对后重试？'))return;
        if(action==='cancel'&&!confirm('取消后将停止后续执行，已产生的数据保持不变。继续？'))return;
        await call(action,{task_id:task.task_id,revision:task.revision});
        if(panel.isConnected)await refresh();
      });
    }
  }
  form.oninput=()=>{pendingKey=undefined};
  form.onsubmit=e=>{
    e.preventDefault();
    run(async()=>{
      const fields=form.elements;
      const interval_sec=Number(fields.interval.value);
      const cron=fields.cron.value.trim(),max_retries=Number(fields.retries.value);
      if(cron&&(interval_sec||Number(fields.delay.value)))throw Error('使用 Cron 时请将首次延迟和间隔都设为 0。');
      if(max_retries&&!confirm('失败的函数可能已经写入业务数据。确认函数支持幂等重试？'))return;
      if(interval_sec && interval_sec<60)throw Error('周期任务间隔至少 60 秒。');
      let event;
      try{event=JSON.parse(fields.payload.value)}catch{throw Error('请填写有效 JSON。')}
      if(!pendingKey)pendingKey=Array.from(crypto.getRandomValues(new Uint8Array(16)),n=>n.toString(16).padStart(2,'0')).join('');
      await call(cron||max_retries?'schedule':'create',{name:fields.fn.value.trim(),event,delay_sec:Number(fields.delay.value),interval_sec,cron,utc_offset:cron?Number(fields.offset.value):0,max_retries,idempotency_key:pendingKey});
      if(!panel.isConnected)return;
      form.reset();pendingKey=undefined;pages.length=1;
      form.parentElement.open=false;
      await refresh();
    });
  };
  $('taskLogs').onclick=()=>openLogsModal(envId);
  $('taskRefresh').onclick=()=>run(refresh);
  $('taskPrev').onclick=()=>run(async()=>{pages.pop();await refresh()});
  $('taskNext').onclick=()=>run(async()=>{pages.push(next);await refresh()});
  run(refresh);
}
