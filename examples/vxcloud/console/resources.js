// Only this adapter knows the PollyDB Studio grid's UI contract. It presents
// immutable rows. Resource changes go through the typed console API.
let gridReady, resourcePage, resourceDialog;
function loadGrid() {
  if (!gridReady) gridReady = new Promise((resolve,reject) => {
    const script = document.createElement('script');
    script.src = '/studio-grid.js?v=2';
    script.onload = () => resolve(window.VxStudioGrid);
    script.onerror = () => { gridReady = null; reject(Error('表格加载失败，请刷新。')); };
    document.head.append(script);
  });
  return gridReady;
}
function mountResourceGrid(grid, env, fields, items, offset, inspect) {
  const tr = value => typeof value === 'function' ? value(s => s) : value;
  const el = (tag,text) => {
    const node = document.createElement(tag);
    node.textContent = tr(text);
    return node;
  };
  const ui = {
    t:tr, option:(label,value) => new Option(tr(label),value),
    set(node,label,attr) {
      if (attr) node.setAttribute(attr, attr === 'title' && node.tagName === 'BUTTON' ? '查看详情' : tr(label));
      else node.textContent = tr(label);
    },
  };
  const table = {sqlName:fields[0][0], keys:[fields[0][0]],
    columns:fields.map(([name,,type],i) => ({name,type:i ? type || 'text' : 'blob'}))};
  const rows = items.map(item => Object.fromEntries(fields.map(([field,key],i) =>
    [field,i ? String(item[key]) : {name:String(item[key]),item}])));
  let sort = -1, dir = 'asc', dispose;
  const mount = () => grid({
    ui, el, $:id => id === 'database' ? {textContent:env.env_id} : $(id),
    button(label,click) { const button = el('button',label); button.onclick = click; return button; },
    blobs:{label:value => value.name, open:(_row,_column,value) => inspect(value.item)},
    table, rows, offset, sort, dir, readOnly:true, changes:() => null,
    notice:msg => toast(tr(msg),'err'),
    order(index) {
      dir = index === sort && dir === 'asc' ? 'desc' : 'asc';
      sort = index;
      const value = row => index ? row[fields[index][0]] : row[fields[0][0]].name;
      rows.sort((a,b) => value(a).localeCompare(value(b),'zh-CN',{numeric:true}) * (dir === 'asc' ? 1 : -1));
      dispose();
      dispose = mount();
    },
  });
  dispose = mount();
  return () => dispose();
}

function closeResourceDialog(force) {
  if (!resourceDialog) return true;
  if (!force && (resourceDialog.busy || (resourceDialog.dirty?.() && !confirm('放弃未保存的文档修改？')))) return false;
  resourceDialog.destroy?.();
  resourceDialog = null;
  return true;
}
function leaveResources() {
  if (!resourcePage) return;
  if (resourceDialog) closeModal(true);
  resourcePage.destroy();
  resourcePage = null;
}
function resourceError(e) {
  return ({
    PREVIEW_CHANGED:'数据已变化，请重新预览后再恢复。',
    BACKUP_RUNNING:'当前自动备份正在执行，请稍后刷新。',
    DATABASE_CAPACITY_EXCEEDED:'数据库容量不足，已回滚本次写入。',
    STORAGE_CAPACITY_EXCEEDED:'云存储容量不足，已回滚本次写入。',
    CAPACITY_UNAVAILABLE:'无法确认剩余容量，请稍后再试。',
    INVALID_POLICY:'请检查执行频率、保留份数和天数。',
    BACKUP_LIMIT:'当前数据超过单份备份上限，未创建备份。',
    BACKUP_DAMAGED:'备份完整性校验失败，请检查备份文件和平台密钥。',
    DUPLICATE_PATH:'存在重复的文件路径，请先区分同名文件。',
    RESOURCE_CHANGED:'资源已变化或同名资源已存在。请重新读取后再操作。',
    RESOURCE_NOT_FOUND:'资源不存在或已删除，请刷新。',
    INVALID_DOCUMENT:'文档必须是 JSON 对象，且不能更改 _id。',
    INVALID_PARAM:'请检查集合名、文档 ID、JSON 字段或文件路径。',
    FILE_TOO_LARGE:'文件超过上传限制。',
  })[e.code] || e.message;
}

function openResources(envId, storage, operations = false) {
  const env = state.environments.find(e => e.env_id === envId);
  if (!env || !switchTab('resources')) return;
  history.replaceState(null,'','#' + (operations ? 'operations/' : storage ? 'storage/' : 'database/') + envId);
  const title = env.project_name + ' / ' + env.env_name;
  const message = $('resMessage'), add = $('resNew');
  const call = (action, data = {}) => api('/api/console/resources/' + action,'POST',{...data,env_id:envId});
  let collection = '', pages = [''], next = '', maxBytes, unmount, generation = 0;
  let healthTimer, checking=false, changes, notification;
  const notify=$('resNotify'), stateText=$('notifyState');
  const page = resourcePage = {destroy() {
    unmount?.();
    search.onsubmit = null;
    $('auditChannel').onchange = null;
    clearTimeout(healthTimer);
    notification?.close();
    changes=undefined;
    notify.onclick=null;
    $('resHealth').replaceChildren();
    $('resUsage').replaceChildren();
    $('usageStamp').textContent = '';
    search.reset();
    for (const button of $('tabResources').querySelectorAll('button[id]')) button.onclick = null;
    for (const id of ['resTitle','resHeading','resCount','resMessage','resHint','freeze']) $(id).replaceChildren();
  }};
  const live = () => page === resourcePage;
  $('resTitle').textContent = title;
  const channels = {console:'控制台',relay:'Workbench',scheduler:'自动任务'};
  const outcomes = {ok:'成功',failed:'失败',pending:'待确认'};
  const labels = {
    create:'新增文档',update:'更新文档',remove:'删除文档',read:'读取文档',upload:'上传文件',
    download:'生成下载链接',delete:'删除文件',import:'导入文档',export:'导出文档',
    fileImport:'导入文件',fileExport:'导出文件',backup:'手动备份',preview:'预览恢复',
    restore:'恢复备份',discard:'删除备份','backup.auto':'自动备份','backup.prune':'清理旧备份',
    'task.run':'执行任务','task.create':'创建任务','task.pause':'暂停任务','task.resume':'恢复任务',
    'task.retry':'重试任务','task.cancel':'取消任务',
    'access-set':'修改集合权限','debug.write':'联调写入','policy.set':'修改备份策略',publish:'在线发布',invoke:'测试云函数',deploy:'部署',rollback:'回滚',variables:'修改变量',credentials:'更新微信凭据',
  };
  function formatBytes(n) {
    let i = 0;
    while (n >= 1024 && i < 4) { n /= 1024; i++; }
    return n.toFixed(i ? 1 : 0) + ' ' + ['B','KiB','MiB','GiB','TiB'][i];
  }
  if (operations) {
    notify.textContent='开启本页桌面通知';
    notify.disabled=false;
    stateText.textContent='仅当前环境，离开运维页即停止';
    notify.onclick=async()=>{
      if(changes){
        changes=undefined;
        notification?.close();
        notify.textContent='开启本页桌面通知';
        stateText.textContent='已关闭';
        return;
      }
      notify.disabled=true;
      try {
        if(!globalThis.isSecureContext || !globalThis.Notification)throw Error('请在支持通知的安全浏览器中打开');
        if(await Notification.requestPermission()!=='granted')throw Error('浏览器未授权桌面通知');
        const {alertChanges}=await import('/alerts.mjs?v=1');
        if(!live())return;
        changes=alertChanges();
        notify.textContent='关闭本页桌面通知';
        stateText.textContent='已开启，离开运维页即停止';
        checkHealth();
      }catch(e){if(live())stateText.textContent=e.message}
      finally{if(live())notify.disabled=false}
    };
  }
  async function checkHealth() {
    if (!live() || checking) return;
    clearTimeout(healthTimer);
    checking=true;
    const box=$('resHealth');
    try {
      if (document.hidden && !changes) return;
      const h=await call('health');
      if (!live()) return;
      const b=h.budget;
      box.replaceChildren();
      const names={database_bytes:'数据库字节',storage_bytes:'云存储字节',calls:'分钟调用次数',event_bytes:'分钟事件字节',errors:'近 5 分钟服务错误',
        rejected:'近 5 分钟限流',slow:'近 5 分钟慢调用（≥ '+h?.slow_ms+' ms）',tasks:'失败或结果未知的任务'};
      for (const alert of h?.alerts || []) {
        const line=document.createElement('div');
        line.className='stat-card';
        line.setAttribute('role','status');
        line.textContent=(alert.level==='error'?'告警':'预警')+' · '+names[alert.code]+' '+alert.value+'，阈值 '+alert.threshold;
        box.append(line);
      }
      if(changes){
        const events=changes(h.alerts);
        if(events.length){
          const levels={warning:'预警',error:'告警',resolved:'恢复'};
          try {
            notification?.close();
            notification=new Notification('微信云 · '+title,{
              body:events.map(e=>levels[e.level]+' · '+names[e.code]).join('\n'),
              tag:'vxcloud-'+envId
            });
          }catch{stateText.textContent='桌面通知失败，请查看本页告警'}
        }
      }
      for(const key of ['database_bytes','storage_bytes']){
        if(!b[key+'_limit'])continue;
        const line=document.createElement('div');
        line.className='stat-card';
        line.textContent=names[key]+' · '+formatBytes(b[key])+' / '+formatBytes(b[key+'_limit']);
        box.append(line);
      }
      const status=document.createElement('div');
      status.className='stat-card';
      const limits=b.calls_limit || b.event_bytes_limit
        ? '本分钟 '+b.calls+' / '+(b.calls_limit || '不限')+' 次 · 事件 '+formatBytes(b.event_bytes)+' / '+(b.event_bytes_limit?formatBytes(b.event_bytes_limit):'不限')+' · '+fmtTime(b.reset_ms)+' 重置'
        : '未启用分钟限额';
      status.textContent=limits+' · '+(h.alerts.length?'告警 '+h.alerts.length+' 项':'暂无告警')+' · '+fmtTime(h.now)+' 更新';
      box.prepend(status);
    } catch(e) {
      if (live()) box.textContent='告警检查失败 · '+resourceError(e);
    } finally {
      checking=false;
      if (live()) healthTimer=setTimeout(checkHealth,30000);
    }
  }
  async function usage() {
    checkHealth();
    const box = $('resUsage');
    box.textContent = '正在统计当前环境…';
    try {
      const data = await call('usage');
      if (!live()) return;
      box.replaceChildren();
      for (const [label,value,note] of [
        ['云数据库',formatBytes(data.documentBytes),data.documents + ' 条文档 · JSON 正文'],
        ['云存储',formatBytes(data.fileBytes),data.files + ' 个文件 · 原件大小'],
        ['环境备份',formatBytes(data.backupBytes),data.backups + ' 份 · 自动 ' + data.automatic + ' 份' + (data.damaged ? ' · 异常 ' + data.damaged : '')],
        ['当前代码',formatBytes(data.codeBytes),data.functions + ' 个函数 · 共 ' + data.releases + ' 个版本'],
        ['近 24 小时调用',data.calls + ' 次',data.errors + ' 次错误 · 累计 ' + data.durationMs + ' ms'],
      ]) {
        const card = document.createElement('div');
        card.className = 'stat-card';
        for (const [text,style] of [[label,'stat-label'],[value,'stat-val'],[note,'stat-sub']]) {
          const line = document.createElement('div');
          line.className = style;
          line.textContent = text;
          card.append(line);
        }
        box.append(card);
      }
      $('usageStamp').textContent = '统计时间 ' + fmtTime(data.now) + ' · 按业务内容统计，未包含索引和数据库开销。备份按每份逻辑大小累计。';
    } catch (e) { if (live()) box.textContent = resourceError(e); }
  }
  function auditDetail(row) {
    dialog('操作详情','<dl id="auditDetail"></dl>');
    const fields = [['操作',row.label],['时间',row.time],['来源',row.source],['执行者',row.actor_id],
      ['对象',row.target || '—'],['结果',row.result],['错误码',row.error_code || '—'],['请求 ID',row.request_id],['记录 ID',row.event_id]];
    for (const [label,value] of fields) {
      const dt = document.createElement('dt'), dd = document.createElement('dd');
      dt.textContent = label;
      dd.textContent = value;
      $('auditDetail').append(dt,dd);
    }
  }
  $('resOps').onclick = () => openResources(envId,false,true);
  $('resOps').classList.toggle('ghost',!operations);
  $('resDocs').classList.toggle('ghost',storage || operations);
  $('usageArea').classList.toggle('hidden',!operations);
  $('auditChannel').classList.toggle('hidden',!operations);
  $('auditChannel').value = '';
  $('auditChannel').onchange = () => show('');
  for (const el of [add,$('resBatch')]) el.classList.toggle('hidden',operations);
  if (operations) usage();

  $('resFiles').classList.toggle('ghost',!storage);
  $('resDocs').onclick = () => openResources(envId,false);
  $('resFiles').onclick = () => openResources(envId,true);
  $('resAccess').onclick = () => {
    const dlg=dialog('集合权限与索引',`
      <label for="accessName">集合名称</label>
      <div class="row"><input id="accessName" maxlength="128" placeholder="可在写入第一条文档前设置">
        <button id="accessLoad" class="btn ghost sm">读取权限</button></div>
      <p class="muted">仅约束当前环境的云函数和 Relay 数据库联调。环境所有者仍可管理文档和恢复备份。</p>
      <label for="accessMode">应用访问</label>
      <select id="accessMode" disabled><option value="write">读写（默认）</option>
        <option value="read">只读</option><option value="deny">禁止访问</option></select>
      <p id="accessState" role="status"></p>
      <h3>内置复合主键</h3>
      <p>项目 → 环境 → 集合 → 文档 ID</p>
      <p class="muted">按字符串 _id 精确查询可匹配完整主键。普通 JSON 字段过滤可能扫描集合。索引由平台维护。</p>
      <div class="modal-foot"><button class="btn" disabled id="accessSave">保存权限</button></div>`);
    const input=$('accessName'), mode=$('accessMode'), save=$('accessSave'), status=$('accessState');
    input.value=collection;
    input.oninput=()=>{ save.disabled=mode.disabled=true; status.textContent='请先读取当前集合权限'; };
    const load=()=>dlg.run(async()=>{
      const key=input.value.trim();
      const current=await call('access',{collection:key});
      if(!dlg.active())return;
      mode.value=current.mode;
      mode.disabled=false;
      save.disabled=true;
      mode.onchange=()=>{save.disabled=mode.value===current.mode};
      status.textContent='当前权限 · '+mode.selectedOptions[0].textContent;
      save.onclick=()=>dlg.run(async()=>{
        if(input.value.trim()!==key || save.disabled)return;
        await call('access-set',{collection:key,mode:mode.value,revision:current.revision});
        dlg.finish('集合权限已更新，新请求生效');
      });
    });
    $('accessLoad').onclick=load;
    if(collection)load();
  };
  $('resBack').onclick = () => show('');
  $('resRefresh').onclick = () => { show(collection); if (operations) usage(); };
  $('resPrev').onclick = () => { pages.pop(); refresh(); };
  $('resNext').onclick = () => { pages.push(next); refresh(); };
  let filter = null;
  const search = $('resSearch');
  search.reset();
  search.onsubmit = event => {
    event.preventDefault();
    const field = $('searchField').value.trim(), op = $('searchOp').value;
    let value = $('searchValue').value;
    if (!field) return toast('请输入字段名，可用点分隔嵌套字段。','err');
    if (op === 'exists' || op === 'missing') value = op === 'exists';
    else if(field!=='_id' || op!=='eq' || value.startsWith('"')) {
      try { value = JSON.parse(value); } catch { /* unquoted string */ }
    }
    filter = {field,op:op === 'missing' ? 'exists' : op,value};
    show(collection);
  };
  $('searchClear').onclick = () => { search.reset(); filter = null; show(collection); };
  $('resBackup').onclick = () => backupDialog();
  $('resBatch').onclick = () => importDialog();
  $('resExportAll').onclick = () => exportDialog();

  function download(name, data, type = 'application/json') {
    const a = document.createElement('a');
    a.href = URL.createObjectURL(new Blob([data],{type}));
    a.download = name;
    a.click();
    setTimeout(() => URL.revokeObjectURL(a.href),30000);
  }

  function importDialog() {
    const dlg = dialog('批量导入',storage ? `
      <p>选择多个文件或一个 .vxfiles 文件包。按控制台用户写入，已有同名文件会使整批取消。</p>
      <input id="batchInput" type="file" multiple>` + footer() : `
      <label for="batchCollection">目标集合</label><input id="batchCollection" maxlength="128">
      <p>支持 JSON 对象数组，或包含 _id 和 document 两列的 Studio CSV。document 为完整 JSON 对象。重复 ID 将取消整批导入。</p>
      <input id="batchInput" type="file" accept=".csv,.json">` + footer());
    function footer() {
      return `<p class="muted">每批最多 ${storage ? '50 个文件' : '500 条文档'}，请求上限 4 MiB。</p>
        <pre id="batchPreview"></pre><div class="modal-foot"><button class="btn" id="batchGo" disabled>确认导入</button></div>`;
    }
    if (!storage) $('batchCollection').value = collection;
    let rows;
    const go = $('batchGo');
    $('batchInput').onchange = event => dlg.run(async () => {
      go.disabled = true;
      $('batchPreview').textContent = '';
      const files = Array.from(event.target.files);
      if (!files.length) return;
      if (files.reduce((n,f) => n + f.size,0) > 6*1024*1024) throw Error('文件过大，请拆分导入。');
      const file = files[0];
      if (storage) {
        if (files.length === 1 && file.name.endsWith('.vxfiles')) {
          const archive = JSON.parse(await file.text());
          if (archive.format !== 'vxfiles-1') throw Error('文件包格式不正确。');
          rows = archive.files;
        } else {
          rows = [];
          for (const input of files) {
            const base64 = await new Promise((resolve,reject) => {
              const reader = new FileReader();
              reader.onload = () => resolve(reader.result.split(',')[1]);
              reader.onerror = () => reject(Error('读取文件失败'));
              reader.readAsDataURL(input);
            });
            rows.push({path:input.name,base64});
          }
        }
      } else {
        const text = (await file.text()).replace(/^\uFEFF/,'');
        if (/\.csv$/i.test(file.name)) {
          const table = {columns:[{name:'_id',required:true},{name:'document',required:true}],keys:['_id']};
          rows = VxStudioTransfer.parse(text,'csv',table).map(row => {
            const data = JSON.parse(row.document);
            if (!data || typeof data !== 'object' || Array.isArray(data) || (Object.hasOwn(data,'_id') && data._id !== row._id)) {
              throw Error('CSV 文档内容或 ID 不一致。');
            }
            return {...data,_id:row._id};
          });
        } else rows = JSON.parse(text);
      }
      if (!dlg.active()) return;
      if (!Array.isArray(rows) || !rows.length || rows.length > (storage ? 50 : 500)) throw Error('请检查数组格式和条数。');
      if (new Blob([JSON.stringify(rows)]).size > 4*1024*1024 - 1024) throw Error('编码后超过 4 MiB，请拆分导入。');
      const preview = storage ? rows.slice(0,5).map(row=>row.path) : rows.slice(0,3);
      $('batchPreview').textContent = '共 ' + rows.length + ' 项 · 预览\n' + JSON.stringify(preview,null,2).slice(0,1600);
      go.disabled = false;
    });
    go.onclick = () => dlg.run(async () => {
      const target = storage ? '' : $('batchCollection').value.trim();
      if (!storage && !target) throw Error('请输入目标集合。');
      if (!confirm('向 ' + title + ' / ' + (target || '云存储') + ' 导入 ' + rows.length + ' 项？')) return;
      const data = await call(storage ? 'fileImport' : 'import',{collection:target,rows});
      collection = target;
      filter = null;
      search.reset();
      dlg.finish('已导入 ' + data.imported + ' 项');
    });
  }

  function exportDialog() {
    const dlg = dialog('批量导出',`
      <p id="exportScope"></p>
      <p class="muted">分批读取所有匹配项，导出期间请避免写入。导出文件含业务数据，请妥善保管。</p>
      <div id="exportProgress" role="status"></div>
      <div class="modal-foot"><button class="btn ghost" id="exportCSV">Studio CSV</button>
      <button class="btn" id="exportJSON">${storage ? '下载文件包' : '下载 JSON'}</button></div>`);
    $('exportScope').textContent = storage ? '导出本环境所有文件，文件包只保留路径和内容。' :
      collection + ' · ' + (filter ? JSON.stringify(filter) : '全部文档');
    $('exportCSV').classList.toggle('hidden',storage);
    function start(csv) {
      dlg.run(async () => {
        const rows = [];
        let after = '', bytes = 0;
        do {
          const data = await call(storage ? 'fileExport' : 'export',{collection,after,filter});
          if (!dlg.active()) return;
          for (const item of data.items) {
            rows.push(item);
            bytes += storage ? item.base64.length : new Blob([item.text]).size;
          }
          if (bytes > 33554432 || rows.length > 10000) throw Error('超过 32 MiB 或 10000 项，请缩小范围或使用环境备份。');
          $('exportProgress').textContent = '已读取 ' + rows.length + ' 项';
          after = data.next;
        } while (after);
        if (!rows.length) throw Error('没有可导出的数据。');
        if (storage) download(envId + '.vxfiles',JSON.stringify({format:'vxfiles-1',files:rows}));
        else if (csv) download(collection + '.csv',VxStudioTransfer.csv(['_id','document'],
          rows.map(row=>({_id:row.doc_id,document:row.text}))),'text/csv;charset=utf-8');
        else download(collection + '.json','[\n' + rows.map(row=>row.text).join(',\n') + '\n]');
        closeModal(true);
      });
    }
    $('exportCSV').onclick = () => start(true);
    $('exportJSON').onclick = () => start(false);
  }

  function backupDialog() {
    const dlg = dialog('环境备份与恢复',`
      <p>保存当前环境的所有文档和文件原件。备份保存在服务器本地，不包含函数、凭据和日志。</p>
      <p class="muted">每份最多 500 条文档、100 个文件，合计 64 MiB。恢复只影响备份内的记录，不删除后来新增的数据。</p>
      <form id="backupRule">
        <div class="row">
          <label>自动备份<select id="ruleInterval">
            <option value="0">关闭</option><option value="1">每小时</option><option value="6">每 6 小时</option>
            <option value="12">每 12 小时</option><option value="24">每 24 小时</option><option value="168">每 7 天</option>
          </select></label>
          <label>保留份数<input id="ruleCount" type="number" min="1" max="100" required></label>
          <label>保留天数<input id="ruleDays" type="number" min="0" max="365" required></label>
        </div>
        <p class="muted">启用或变更频率后尽快执行一次。新备份成功后按份数和天数清理自动备份，至少留一份。天数填 0 表示仅按份数。手动备份始终保留。</p>
        <div class="row"><button class="btn sm" id="saveRule">保存策略</button>
          <button type="button" class="btn ghost sm" id="ruleReload">刷新状态</button></div>
        <p id="ruleStatus" role="status"></p>
      </form>
      <button class="btn" id="createBackup">创建手动备份</button>
      <div id="backupList"></div><div id="backupPlan" role="status"></div>`);
    const plan = $('backupPlan');
    function renderRule(rule) {
      $('ruleInterval').value = rule.intervalHours;
      $('ruleCount').value = rule.keepCount;
      $('ruleDays').value = rule.keepDays;
      $('ruleStatus').textContent = (rule.running ? '正在执行' : !rule.intervalHours ? '已关闭' :
        '下次计划 ' + fmtTime(rule.next)) + ' · 上次成功 ' + fmtTime(rule.lastSuccess) +
        (rule.error ? ' · 最近异常 ' + rule.error : '');
    }
    $('backupRule').onsubmit = event => {
      event.preventDefault();
      dlg.run(async () => {
        const rule = await call('policy-set',{intervalHours:Number($('ruleInterval').value),
          keepCount:Number($('ruleCount').value),keepDays:Number($('ruleDays').value)});
        if (!dlg.active()) return;
        renderRule(rule);
        toast('自动备份策略已保存');
      });
    };
    async function reload() {
      const rule = await call('policy');
      if (!dlg.active()) return;
      renderRule(rule);
      await list();
    }
    $('ruleReload').onclick = () => dlg.run(reload);
    async function list() {
      plan.replaceChildren();
      const data = await call('backups');
      if (!dlg.active()) return;
      const box = $('backupList');
      box.textContent = data.items.length ? '' : '尚无备份';
      for (const item of data.items) {
        const row = document.createElement('div');
        row.className = 'row';
        const label = document.createElement('span');
        label.textContent = item.damaged ? item.id + ' · 校验失败' :
          (item.automatic ? '自动 · ' : '手动 · ') + fmtTime(item.created) + ' · 文档 ' + item.documents + ' · 文件 ' + item.files + ' · ' + item.bytes + ' 字节';
        const preview = document.createElement('button'), discard = document.createElement('button');
        preview.className = discard.className = 'btn ghost sm';
        preview.textContent = '预览恢复';
        preview.disabled = !!item.damaged;
        discard.textContent = '删除';
        discard.onclick = () => dlg.run(async () => {
          if (!confirm('永久删除备份 ' + item.id + '？')) return;
          await call('discard',{id:item.id});
          if (dlg.active()) await list();
        });
        preview.onclick = () => dlg.run(async () => {
          plan.replaceChildren();
          const delta = await call('preview',{id:item.id});
          if (!dlg.active()) return;
          const info = document.createElement('p');
          info.textContent = fmtTime(item.created) + ' · 缺失 ' + delta.missing + ' · 冲突 ' + delta.conflicts + ' · 相同 ' + delta.unchanged;
          plan.append(info);
          for (const mode of ['missing','replace']) {
            const button = document.createElement('button');
            const count = delta.missing + (mode === 'replace' ? delta.conflicts : 0);
            button.className = mode === 'missing' ? 'btn' : 'btn ghost';
            button.textContent = mode === 'missing' ? '仅补缺失' : '补缺失并覆盖冲突';
            button.disabled = !count || (mode === 'replace' && !delta.conflicts);
            button.onclick = () => dlg.run(async () => {
              if (!confirm(title + ' · ' + button.textContent + '，将写入 ' + count + ' 项。确认恢复？')) return;
              const data = await call('restore',{id:item.id,mode,token:delta.token});
              dlg.finish('已恢复 ' + data.restored + ' 项');
            });
            plan.append(button);
          }
        });
        row.append(label,preview,discard);
        box.append(row);
      }
    }
    $('createBackup').onclick = () => dlg.run(async () => {
      await call('backup');
      if (dlg.active()) await list();
    });
    dlg.run(reload);
  }

  function show(value) {
    if (value !== collection) { filter = null; search.reset(); }
    collection = value;
    pages = [''];
    refresh();
  }
  async function refresh() {
    const request = ++generation;
    unmount?.();
    unmount = null;
    search.classList.toggle('hidden',!collection);
    $('resBatch').disabled = $('resExportAll').disabled = true;
    $('resExportAll').classList.toggle('hidden', !collection && !storage);
    $('resHeading').textContent = operations ? '操作审计' : storage ? '环境文件' : collection || '文档集合';
    $('resAccess').classList.toggle('hidden', storage || operations);
    $('resBack').classList.toggle('hidden', !collection);
    $('resHint').textContent = operations ? '点击操作查看执行者、请求 ID 和结果。待确认表示任务仍在执行或未记录最终状态。' : storage ? '点击路径查看文件信息、预览或下载。相同路径可以属于不同用户。'
      : collection ? '点击文档 ID 查看和编辑 JSON。删除最后一条文档后，集合会从列表消失。'
      : '点击集合名浏览文档。写入第一条文档即可创建集合。';
    $('resTools').classList.add('hidden');
    $('resPages').classList.add('hidden');
    add.textContent = storage ? '上传文件' : collection ? '新建文档' : '新建集合';
    add.disabled = true;
    message.classList.remove('error');
    message.textContent = '正在加载…';
    try {
      const [grid, data] = await Promise.all([loadGrid(),call(operations ? 'audit' : storage ? 'files' : collection ? 'documents' : 'collections',
        operations ? {channel:$('auditChannel').value,before:pages[pages.length-1]} :
        {collection,filter,after:pages[pages.length-1]})]);
      if (!live() || request !== generation) return;
      if (operations) for (const row of data.items) {
        row.label = labels[row.action] || row.action;
        row.time = fmtTime(row.created_ms);
        row.result = outcomes[row.outcome] || row.outcome;
        row.source = channels[row.channel] || row.channel;
      }
      maxBytes = data.maxBytes;
      next = data.next;
      $('resBatch').disabled = $('resExportAll').disabled = false;
      add.disabled = false;
      add.onclick = () => storage ? upload() : documentDialog();
      message.textContent = filter ? '当前条件 · ' + JSON.stringify(filter) + (data.items.length ? '' : ' · 无匹配文档') : data.items.length ? '' : operations ? '暂无操作记录。' : storage ? '还没有文件，上传第一个文件。' : '暂无数据，可新建第一条文档。';
      if(filter) message.textContent += filter.field==='_id' && filter.op==='eq' && typeof filter.value==='string'
        ? ' · 完整主键条件' : ' · JSON 字段过滤，可能扫描集合';
      $('resPages').classList.toggle('hidden', !data.items.length && pages.length === 1);
      $('resPrev').disabled = pages.length === 1;
      $('resNext').disabled = !next;
      $('resCount').textContent = '第 ' + pages.length + ' 页 · ' + data.items.length + ' 条';
      if (!data.items.length) return;
      $('resTools').classList.remove('hidden');
      const fields = operations ? [['操作','label'],['执行时间','time'],['来源','source'],['结果','result'],['对象','target']] : storage ? [['文件路径','path'],['字节','bytes','bigint'],['所有者','owner'],['SHA-256','sha256']]
        : collection ? (data.items[0].preview !== undefined ? [['文档 ID','doc_id'],['内容预览','preview']] : [['文档 ID','doc_id']]) : [['集合名称','collection_name'],['文档数','total','bigint']];
      unmount = mountResourceGrid(grid,env,fields,data.items,(pages.length-1)*20,
        row => operations ? auditDetail(row) : storage ? fileDialog(row) : collection ? documentDialog(row.doc_id) : show(row.collection_name));
    } catch (e) {
      if (!live() || request !== generation) return;
      message.classList.add('error');
      message.textContent = resourceError(e);
    }
  }

  function dialog(label, html) {
    const dlg = resourceDialog = {busy:false};
    openModal(label + ' · ' + title, html + '<div role="alert" id="resError"></div>', {wide:true});
    dlg.active = () => live() && resourceDialog === dlg;
    dlg.run = async work => {
      if (dlg.busy || !dlg.active()) return;
      dlg.busy = true;
      $('modalBody').inert = true;
      $('resError').textContent = '';
      try { await work(); }
      catch (error) { if (dlg.active()) $('resError').textContent = resourceError(error); }
      finally {
        dlg.busy = false;
        if (dlg.active()) $('modalBody').inert = false;
      }
    };
    dlg.finish = text => {
      if (!dlg.active()) return;
      closeModal(true);
      toast(text);
      show(collection);
    };
    return dlg;
  }

  function documentDialog(id) {
    const dlg = dialog(id ? '编辑文档' : '新建文档', `
      <label for="resCollection">集合名称</label><input id="resCollection" maxlength="128" placeholder="例如 orders">
      <label for="resId">文档 ID</label><input id="resId" maxlength="128" placeholder="留空自动生成">
      <div id="resEditor">加载 JSON 编辑器…</div>
      <div class="row"><button id="resFormat" class="btn ghost sm">格式化</button>
        <button id="resView" class="btn ghost sm">树形视图</button>
        <button id="resExport" class="btn ghost sm">导出 JSON</button>
        <button id="resImport" class="btn ghost sm">导入 JSON</button>
        <input id="resInput" type="file" accept=".json" hidden></div>
      <div id="resTree"></div>
      <div class="modal-foot"><button id="resDelete" class="btn ghost">删除文档</button>
        <button id="resSave" class="btn">保存文档</button></div>`);
    $('resCollection').value = collection;
    $('resCollection').disabled = !!collection;
    $('resId').value = id || '';
    $('resId').disabled = !!id;
    $('resDelete').classList.toggle('hidden',!id);
    dlg.run(async () => {
      const [studio, data] = await Promise.all([loadStudio(), id ? call('read',{collection,id}) : {text:'{\n  "name": "示例"\n}'}]);
      if (!dlg.active()) return;
      $('resEditor').replaceChildren();
      let editor;
      const setText = text => {
        editor?.view.destroy();
        $('resTree').replaceChildren();
        editor = studio.documentView($('resEditor'),text,'json',() => $('resTree').replaceChildren());
      };
      setText(data.text);
      dlg.dirty = () => editor.value() !== data.text;
      dlg.destroy = () => editor.view.destroy();
      $('resFormat').onclick = () => dlg.run(() => editor.reformat(false));
      $('resView').onclick = () => dlg.run(() => {
        const out = $('resTree');
        if (out.childNodes.length) out.replaceChildren();
        else studio.showJSON(editor.value(),out,null,editor.view);
      });
      $('resExport').onclick = () => dlg.run(() => {
        JSON.parse(editor.value());
        const a = document.createElement('a');
        a.href = URL.createObjectURL(new Blob([editor.value()],{type:'application/json'}));
        a.download = (id || 'document') + '.json';
        a.click();
        setTimeout(() => URL.revokeObjectURL(a.href), 30000);
      });
      $('resImport').onclick = () => $('resInput').click();
      $('resInput').onchange = e => dlg.run(async () => {
        const file = e.target.files[0];
        if (!file) return;
        if (file.size > 16*1024*1024) throw Error('文件过大');
        const text = await file.text();
        JSON.parse(text);
        if (dlg.active() && (!dlg.dirty() || confirm('替换当前草稿？'))) setText(text);
      });
      $('resSave').onclick = () => dlg.run(async () => {
        const target = $('resCollection').value.trim(), value = JSON.parse(editor.value());
        const key = $('resId').value.trim() || value?._id;
        if (!/^[a-zA-Z0-9_-]{1,128}$/.test(target)) throw Error('集合名只能使用字母、数字、下划线或短横线。');
        await call(id ? 'update' : 'create',{collection:target,id:key,revision:data.revision,document:value});
        collection = target;
        dlg.finish('文档已保存');
      });
      $('resDelete').onclick = () => dlg.run(async () => {
        if (!confirm('从 ' + title + ' 永久删除 ' + collection + '/' + id + '？')) return;
        await call('remove',{collection,id,revision:data.revision});
        dlg.finish('文档已删除');
      });
    });
  }

  function upload() {
    const dlg = dialog('上传文件',`
      <label for="resFile">本地文件</label><input type="file" id="resFile">
      <label for="resPath">云路径</label><input id="resPath" placeholder="例如 images/logo.png">
      <p class="muted">上限 ${maxBytes} 字节。文件属于本环境的控制台模拟用户，同名文件不会被覆盖。</p>
      <div class="modal-foot"><button id="resUpload" class="btn">上传</button></div>`);
    $('resFile').onchange = e => { $('resPath').value = e.target.files[0]?.name || ''; };
    $('resUpload').onclick = () => dlg.run(async () => {
      const file = $('resFile').files[0], path = $('resPath').value;
      if (!file || !path || file.size > maxBytes) throw Error('请选择符合大小限制的文件并填写云路径。');
      const base64 = await new Promise((resolve,reject) => {
        const reader = new FileReader();
        reader.onload = () => resolve(reader.result.split(',')[1]);
        reader.onerror = () => reject(Error('无法读取文件'));
        reader.readAsDataURL(file);
      });
      if (!dlg.active()) return;
      await call('upload',{path,base64});
      dlg.finish('上传成功');
    });
  }

  function fileDialog(row) {
    const dlg = dialog('文件详情',`
      <div id="resDetails"></div>
      <div class="modal-foot"><button id="resDelete" class="btn ghost">删除文件</button>
      <button class="btn ghost" id="resCopy">复制文件 ID</button>
      <button class="btn" id="resDownload">下载</button></div>`);
    const details = $('resDetails');
    for (const [key,value] of Object.entries(row)) {
      if (key === 'revision') continue;
      const line = document.createElement('p');
      line.textContent = ({path:'路径',fileID:'文件 ID',bytes:'字节数',owner:'所有者',sha256:'SHA-256'})[key] + ' · ' + value;
      details.append(line);
    }
    const key = {fileID:row.fileID,revision:row.revision};
    $('resCopy').onclick = () => copyText(row.fileID,'文件 ID');
    $('resDownload').onclick = () => dlg.run(async () => {
      const {url} = await call('download',key);
      if (!dlg.active()) return;
      const a = document.createElement('a');
      a.href = url;
      a.download = row.path.split('/').pop();
      a.referrerPolicy = 'no-referrer';
      a.click();
    });
    $('resDelete').onclick = () => dlg.run(async () => {
      if (!confirm('从 ' + title + ' 永久删除 ' + row.path + '？')) return;
      await call('delete',key);
      dlg.finish('文件已删除');
    });
    if (/\.(png|jpe?g|webp|gif)$/i.test(row.path) && row.bytes <= 2097152) {
      dlg.run(async () => {
        const {url} = await call('download',key);
        if (!dlg.active()) return;
        const image = new Image();
        image.alt = row.path;
        image.referrerPolicy = 'no-referrer';
        image.src = url;
        details.prepend(image);
      });
    }
  }
  refresh();
}
