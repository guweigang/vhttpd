// Loaded by the console shell. Studio is fetched only when opening an environment.
let activeWorkspace, studioReady;
function loadStudio() {
  if (!studioReady) studioReady = new Promise((resolve, reject) => {
    const script = document.createElement('script');
    script.src = '/studio-document.js?v=2';
    script.onload = () => resolve(window.StudioEditors);
    script.onerror = () => { studioReady = null; reject(Error('编辑器加载失败，请重新打开。')); };
    document.head.append(script);
  });
  return studioReady;
}
function leaveFunctions(force = false) {
  if (!force && activeWorkspace && !activeWorkspace.discard()) return false;
  activeWorkspace?.destroy();
  activeWorkspace = null;
  return true;
}
function clearTestSessions() {
  try {
    for (const key of Object.keys(sessionStorage)) {
      if (key.startsWith('vxcloud:tests:')) sessionStorage.removeItem(key);
    }
  } catch {}
}
window.addEventListener('beforeunload', event => {
  if (activeWorkspace?.dirty()) { event.preventDefault(); event.returnValue = ''; }
});

function openFunctions(envId) {
  const env = state.environments.find(e => e.env_id === envId);
  if (!env || !switchTab('functions')) return;
  history.replaceState(null, '', '#functions/' + envId);
  const title = env.project_name + ' / ' + env.env_name;
  const panel = $('fnPanel'), status = $('fnStatus'), select = $('fnSelect'), name = $('fnName');
  const result = $('fnResult'), guide = $('fnGuide');
  const call = (op, data = {}) => api('/api/console/functions/' + op, 'POST', {env_id:envId, ...data});
  const scope = JSON.stringify([state.user.userId, envId]);
  const historyKey = () => 'vxcloud:tests:' + scope + ':' + selected;
  const sample = "exports.main = async event => {\n  return { message: '你好，' + (event.name || '微信云') };\n};\n";
  const original = new Map(), edits = new Map();
  const validFile = path => /^(?:[\w-][\w.-]*\/)*[\w-][\w.-]*\.(js|cjs|json)$/.test(path);
  let studio, code, args, version, names, selected, current, files, tests, output, tree, busy, ready = false;
  const dirty = () => edits.size > 0;
  const modified = () => dirty() && !(!selected && edits.size === 1 && edits.get('index.js') === sample && (!name.value || name.value === 'hello'));
  const discard = () => !modified() || confirm('放弃当前函数所有未发布的文件修改？');
  const workspace = activeWorkspace = {discard, dirty:modified, destroy() {
    code?.view.destroy();
    args?.view.destroy();
    for (const id of ['fnFiles','fnHistory','fnSource','fnEvent','fnResult','fnSelect','fnStatus','fnTitle','fnPath','fnVersion']) $(id).replaceChildren();
    for (const el of $('tabFunctions').querySelectorAll('button,select,input')) {
      el.onclick = el.onchange = el.oninput = null;
    }
    name.value = '';
    panel.inert = true;
  }};
  const live = () => workspace === activeWorkspace;
  function message(text, error = false) {
    status.textContent = text;
    status.classList.toggle('error', error);
  }
  async function run(task) {
    if (busy || !live()) return;
    busy = panel.inert = true;
    message('处理中…');
    try {
      const text = await task();
      if (live()) message(text || '修改保留在本页，发布后生效。');
    } catch (e) {
      if (!live()) return;
      select.value = selected || '';
      message(e.code === 'RELEASE_CHANGED' ? '版本已变化。请复制草稿后重新打开工作空间。' : e.message, true);
    } finally {
      busy = false;
      if (live()) {
        panel.inert = !ready;
        if (ready && !selected && !name.value) name.focus();
      }
    }
  }
  function progress() {
    const steps = guide.querySelectorAll('li');
    steps[0].classList.toggle('done', !!selected || !!name.value.trim());
    steps[1].classList.toggle('done', !!selected);
    steps[2].classList.toggle('done', tests.some(t => t.ok && t.version === version));
  }
  function redraw() {
    $('fnPath').textContent = current + (edits.has(current) ? '  •' : '');
    $('fnVersion').textContent = (version || '尚未发布') + (dirty() ? ' · ' + edits.size + ' 个文件有改动' : '');
    $('fnPublish').disabled = !dirty() || !(selected || name.value.trim());
    $('fnInvoke').disabled = !selected || dirty();
    $('fnLogs').disabled = !selected;
    $('fnDelete').disabled = $('fnRename').disabled = current === 'index.js';
    $('fnFiles').replaceChildren(...files.map(path => {
      const button = document.createElement('button');
      button.textContent = (edits.has(path) ? '• ' : '') + path;
      button.classList.toggle('active', current === path);
      button.disabled = !validFile(path);
      button.onclick = () => run(() => openFile(path));
      return button;
    }));
    progress();
  }
  function edit(path, text) {
    if (original.get(path) === text || (text === null && !original.has(path))) edits.delete(path);
    else edits.set(path, text);
  }
  async function openFile(path) {
    if (!edits.has(path) && !original.has(path)) {
      const data = await call('read', {name:selected, release_id:version, path});
      if (!live()) return;
      original.set(path, data.source);
    }
    const text = edits.get(path) ?? original.get(path);
    current = path;
    code?.view.destroy();
    const update = () => {
      const wasChanged = edits.has(path);
      edit(path, code.value());
      if (wasChanged !== edits.has(path)) redraw();
    };
    code = path.endsWith('.json')
      ? studio.documentView($('fnSource'), text, 'json', update)
      : studio.javascriptView($('fnSource'), text, update);
    redraw();
  }
  function changePath(rename) {
    const path = prompt(rename ? '输入新路径，引用此文件的代码需手动更新。' : '输入文件路径，例如 lib/helper.js 或 data.json', rename ? current : '')?.trim();
    if (!path || path === current) return;
    if (!validFile(path) || files.includes(path) || path.split('/').includes('node_modules')) {
      message('请使用未占用的相对路径，支持 .js、.cjs、.json。', true);
      return;
    }
    const text = rename ? code.value() : path.endsWith('.json') ? '{}' : '';
    if (rename) removeFile(current);
    files.push(path);
    edit(path, text);
    run(() => openFile(path));
  }
  function removeFile(path) {
    files = files.filter(f => f !== path);
    if (original.has(path)) edit(path, null);
    else edits.delete(path);
  }
  function renderOutput(data, asTree = false) {
    output = data;
    tree = asTree;
    $('fnTree').disabled = !data;
    $('fnTree').textContent = tree ? '源文本' : '树形视图';
    result.replaceChildren();
    if (tree) studio.showJSON(JSON.stringify(data), result);
    else result.textContent = data ? JSON.stringify(data, null, 2) : '测试后在这里查看返回值和请求 ID。';
  }
  function setArgs(text) {
    args?.view.destroy();
    args = studio.documentView($('fnEvent'), text, 'json', () => {});
  }
  function renderHistory() {
    $('fnClear').disabled = !tests.length;
    $('fnHistory').replaceChildren(...tests.map(test => {
      const row = document.createElement('button');
      row.textContent = (test.ok ? '成功' : '失败') + ' · ' + fmtTime(test.at) + ' · ' + test.version;
      row.onclick = () => {
        if (test.input !== null) setArgs(test.input);
        renderOutput(test.data);
        message((test.input === null ? '参数过大，未保存。' : '已恢复参数。') + '再次测试将执行当前已发布版本。');
      };
      return row;
    }));
    progress();
  }
  function saveTests() {
    try {
      if (tests.length) sessionStorage.setItem(historyKey(), JSON.stringify(tests));
      else sessionStorage.removeItem(historyKey());
    } catch { toast('浏览器存储不可用，历史仅保留在当前页面。', 'err'); }
    renderHistory();
  }
  async function load(next) {
    const data = next ? await call('read', {name:next, release_id:version}) : null;
    if (!live()) return;
    selected = next;
    files = data?.files || ['index.js'];
    original.clear();
    edits.clear();
    if (next) original.set('index.js', data.source);
    else edits.set('index.js', sample);
    select.replaceChildren(new Option('＋ 新建函数', ''), ...names.map(n => new Option(n,n)));
    select.value = next;
    name.hidden = !!next;
    name.value = names.length ? '' : 'hello';
    tests = [];
    if (next) {
      try { tests = JSON.parse(sessionStorage.getItem(historyKey()) || '[]').slice(0,15); } catch {}
    }
    setArgs('{ "name": "微信云" }');
    renderOutput(null);
    renderHistory();
    await openFile('index.js');
    ready = true;

  }
  function choose(next) {
    if (discard()) run(() => load(next));
    else select.value = selected;
  }
  $('fnTitle').textContent = '云函数 · ' + title;
  guide.classList.add('hidden');
  $('fnHelp').onclick = () => guide.classList.toggle('hidden');
  $('fnHide').onclick = () => guide.classList.add('hidden');
  $('fnLogs').onclick = () => openLogsModal(envId, selected);
  $('fnLogs').disabled = true;
  $('fnNew').onclick = () => choose('');
  select.onchange = () => choose(select.value);
  name.oninput = redraw;
  $('fnAdd').onclick = () => changePath(false);
  $('fnRename').onclick = () => changePath(true);
  $('fnDelete').onclick = () => {
    if (!confirm('从下一版本删除 ' + current + '？')) return;
    removeFile(current);
    run(() => openFile('index.js'));
  };
  $('fnPublish').onclick = () => {
    const target = selected || name.value.trim();
    if (!/^[A-Za-z][A-Za-z0-9_-]{0,63}$/.test(target)) return message('函数名以字母开头，仅使用字母、数字、下划线或短横线。', true);
    if (!selected && names.includes(target)) return message('同名函数已存在，请从列表中选择。', true);
    const changes = Array.from(edits, ([path,source]) => ({path,source}));
    const summary = changes.map(c => (c.source === null ? '删除 ' : '写入 ') + c.path).join('\n');
    if (!confirm('发布 ' + target + ' 到 ' + title + '？立即生效。\n' + summary)) return;
    run(async () => {
      const data = await call('publish', {name:target, release_id:version, changes});
      env.active_release_id = data.release_id;
      renderProjectsAndEnvs();
      if (!live()) return;
      version = data.release_id;
      names = data.functions;
      selected = target;
      select.replaceChildren(new Option('＋ 新建函数', ''), ...names.map(n => new Option(n,n)));
      select.value = target;
      name.hidden = true;
      for (const [path, text] of edits) {
        if (text === null) original.delete(path);
        else original.set(path,text);
      }
      edits.clear();
      redraw();
      return '发布成功，可以测试已发布版本。';
    });
  };
  $('fnTree').onclick = () => renderOutput(output, !tree);
  $('fnClear').onclick = () => { tests = []; saveTests(); renderOutput(null); };
  $('fnFormat').onclick = () => run(() => args.reformat(false));
  $('fnInvoke').onclick = () => run(async () => {
    const input = args.value(), event = JSON.parse(input);
    if (!event || Array.isArray(event) || typeof event !== 'object') throw Error('测试参数必须是 JSON 对象。');
    let data, ok = true;
    try {
      data = await call('invoke', {name:selected, release_id:version, event});
    } catch (e) {
      if (!e.requestId || e.code === 'RELEASE_CHANGED') throw e;
      data = {error:e.message, requestId:e.requestId};
      ok = false;
    }
    if (!live()) return;
    renderOutput(data);
    tests.unshift({at:Date.now(), version, ok, input:input.length <= 16384 ? input : null,
      data:JSON.stringify(data).length <= 32768 ? data : {requestId:data.requestId, note:'结果过大，仅保留请求 ID'}});
    tests.length = Math.min(tests.length,15);
    saveTests();
    if (!ok) throw Error(data.error);
    return '测试成功 · ' + data.requestId;
  });
  return run(async () => {
    const [data, editor] = await Promise.all([call('list'), loadStudio()]);
    if (!live()) return;
    studio = editor;
    names = data.functions;
    version = data.release_id;
    guide.classList.toggle('hidden', !!names.length);
    await load(names[0] || '');
  });
}
