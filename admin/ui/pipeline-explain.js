(function (root) {
  const reasons = {
    method: '方法不匹配', host: 'Host 不匹配', path: '路径不匹配',
    host_suffix: '域名后缀不匹配', source_cidr: '来源 IP 不在指定网段',
    source_unknown: '无法确认来源 IP，请检查直接对端和可信代理链',
    source_country: '来源国家或地区不匹配', country_unknown: '来源 IP 无可用地域记录',
    header: '请求头不匹配', query: '查询参数不匹配',
    required_header: '必需请求头缺失或不符合要求', denied_query: '查询参数被策略拒绝',
    body_limit: '请求体超过大小限制', forward: 'Forward', matched: '命中出口',
    no_match: '没有匹配的普通 HTTP 规则', unavailable: 'Forward 目标不可用',
    depth_limit: '超过 Forward 跳数限制'
  };
  const errors = {
    invalid_header: '请检查请求头，Host 请在单独的输入框填写。',
    invalid_request: '请检查方法、路径和请求体大小。路径应以 / 开头，不能包含空格或 #。',
    unknown_http_listener: '找不到当前 HTTP 入口，请刷新运行计划。',
    request_too_large: '模拟参数过长，请控制在 32 KiB 内。',
    forbidden: '登录已失效，请重新登录。'
  };

  function parseHeaders(text) {
    const headers = Object.create(null);
    for (const line of text.split(/\r?\n/)) {
      if (!line.trim()) continue;
      const colon = line.indexOf(':');
      const key = line.slice(0, colon).trim().toLowerCase();
      if (colon <= 0 || !key || /\s/.test(key) || key === 'host') throw Error(errors.invalid_header);
      if (key in headers) throw Error('同名请求头请合并到一行。');
      headers[key] = line.slice(colon + 1).trim();
    }
    return headers;
  }

  function describe(step) {
    const detail = [reasons[step.result] || step.result, step.field].filter(Boolean);
    if (step.status) detail.push('HTTP ' + step.status);
    if (step.result === 'forward' || step.result === 'matched') {
      detail.push(step.egress);
      if (step.engine) detail.push('engine:' + step.engine + (step.kind ? ' (' + step.kind + ')' : ''));
    }
    return detail.filter(Boolean).join(' · ');
  }

  function render(result, output) {
    const title = document.createElement('strong');
    const end = result.steps.at(-1);
    const rejected = ['required_header', 'denied_query', 'body_limit'].includes(result.outcome);
    title.textContent = rejected ? '模拟结果 · HTTP ' + end.status + ' · ' + end.pipeline + ' 拒绝请求'
      : '模拟结果 · ' + (reasons[result.outcome] || result.outcome);
    title.className = rejected ? 'stopped' : '';
    output.replaceChildren(title);
    let list;
    let last;
    for (const step of result.steps) {
      if (step.listener !== last) {
        const heading = document.createElement('h4');
        heading.textContent = (last ? '↓  ' : '') + 'listener:' + step.listener;
        list = document.createElement('ol');
        output.append(heading, list);
        last = step.listener;
      }
      const row = document.createElement('li');
      row.className = !step.egress ? 'skip' : step.status >= 400 ? 'reject' : 'hit';
      const id = document.createElement('code');
      id.textContent = step.pipeline;
      const detail = document.createElement('span');
      detail.textContent = describe(step);
      row.append(id, detail);
      const refs = [...(step.policies || []), ...(step.transforms || [])];
      if (refs.length) {
        const note = document.createElement('small');
        note.textContent = '配置引用 · ' + refs.join(' · ');
        row.append(note);
      }
      list.append(row);
    }
  }

  function mount(form, apiRequest) {
    const field = name => form.elements.namedItem(name);
    const output = form.querySelector('[role=status]');
    const button = form.querySelector('button');
    const listener = field('listener');
    let sequence = 0;
    function clear() {
      sequence++;
      output.replaceChildren();
      button.disabled = !listener.value;
    }
    form.addEventListener('input', clear);
    form.addEventListener('submit', async event => {
      event.preventDefault();
      const id = ++sequence;
      button.disabled = true;
      output.textContent = '正在匹配运行中的路由…';
      try {
        let headers;
        try { headers = parseHeaders(field('headers').value); }
        catch (error) { output.textContent = error.message; return; }
        const data = {listener: listener.value, method: field('verb').value,
          host: field('host').value.trim(), target: field('target').value.trim(),
          client_ip: field('client_ip').value.trim(), body_bytes: Number(field('body_bytes').value), headers};
        const result = await apiRequest('/admin/http/explain', {method:'POST',
          headers:{'content-type':'application/json'}, body:JSON.stringify(data)});
        if (id === sequence) render(result, output);
      } catch (error) {
        if (id === sequence) output.textContent = errors[error.message] || '无法模拟，请确认已登录且实例支持 Pipeline Explain。';
      } finally {
        if (id === sequence) button.disabled = !listener.value;
      }
    });
    let previous = '';
    return listeners => {
      const entries = listeners.filter(item => !item.is_control && item.protocol === 'http');
      const signature = JSON.stringify(entries.map(item => [item.listener_id, item.transport]));
      if (signature === previous) return;
      previous = signature;
      const current = listener.value;
      listener.replaceChildren(...entries.map(item => new Option(item.listener_id +
        (item.transport === 'internal' ? ' · 内部' : ''), item.listener_id)));
      if (!entries.length) {
        form.reset();
        listener.add(new Option('暂无 HTTP 入口', ''));
      }
      listener.value = entries.find(item => item.listener_id === current)?.listener_id ||
        entries.find(item => item.transport !== 'internal')?.listener_id || entries[0]?.listener_id || '';
      clear();
    };
  }

  function trace(sample) {
    const hops = Array.isArray(sample.hops) ? sample.hops : [];
    const path = hops.map(hop => hop.listener + ' / ' + (hop.pipeline || '无匹配规则'));
    if (sample.rejection) path.push(reasons[sample.rejection] || sample.rejection);
    return path.join(' → ');
  }

  root.PipelineExplain = { mount, parseHeaders, describe, trace };
  if (typeof module === 'object') module.exports = root.PipelineExplain;
})(globalThis);
