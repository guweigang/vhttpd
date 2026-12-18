// © Bullsoft.org
(function (root) {
  const key = row => JSON.stringify([row.listener, row.observation_id]);
  const route = row => JSON.stringify([row.listener, row.pipeline_id]);
  const list = value => Array.isArray(value) ? value : [];
  const matches = (values, text) => values.join(' ').toLowerCase().includes(text.trim().toLowerCase());

  function samples(errors, detail, filter, seconds, now) {
    const rows = new Map();
    function add(row) {
      if (!row?.observation_id || !(row.at_unix >= now - seconds && row.at_unix <= now)) return;
      if (!filter || route(row) === filter) rows.set(key(row), row);
    }
    errors.forEach(add);
    if (detail && filter === JSON.stringify([detail.listener, detail.pipeline]) && detail.window_seconds === seconds) {
      for (const item of list(detail.requests)) add({...item.request, listener:detail.listener});
    }
    return [...rows.values()].sort((a,b) => b.at_unix-a.at_unix || b.observation_id.localeCompare(a.observation_id));
  }

  // Measured nested intervals only. Stage totals have no start timestamps.
  function intervals(row) {
    const total = row.duration_us;
    if (!Number.isSafeInteger(total) || total <= 0) return [];
    const hops = list(row.hops);
    if (!hops.length) return [];
    let left = 0, right = total;
    const bars = [];
    for (const hop of hops) {
      const {start_us:start, duration_us:duration} = hop;
      if (!Number.isSafeInteger(start) || !Number.isSafeInteger(duration) ||
          start < left || duration < 0 || start+duration > right ||
          (!bars.length && (start !== 0 || duration !== total))) return [];
      left = start;
      right = start+duration;
      bars.push({...hop, offset:100*start/total, width:100*duration/total});
    }
    return bars;
  }

  function mount({$, esc, loadEndpoint, selectView, renderRequestStages}) {
    let business, active, chosen = '', rows = [], logs = [], revision = 0, logRevision = 0;
    const scope = $('traceRoute'), query = $('traceQuery'), seconds = $('traceWindow');
    const time = value => new Date(value * 1000).toLocaleString();
    const duration = row => Number.isFinite(row.duration_us) ? row.duration_us < 1000 ?
      row.duration_us + ' µs' : (row.duration_us / 1000).toFixed(2) + ' ms' : row.duration_ms + ' ms';

    function waterfall(row) {
      const bars = intervals(row);
      if (!bars.length) return '<p class="panel-hint">没有可用的逐跳计时。</p>';
      return '<h4>Forward 时间轴</h4><div class="trace-axis"><span>0</span><span>'+esc(duration(row))+'</span></div>' +
        bars.map(bar => '<div class="trace-hop"><div><b>'+esc(bar.listener)+'</b> · '+esc(bar.pipeline || '无匹配规则')+
          '</div><span>+'+bar.start_us+' µs · '+esc(duration(bar))+'</span><div class="trace-track"><i style="left:'+
          bar.offset+'%;width:'+bar.width+'%"></i></div></div>').join('') +
        '<p class="panel-hint">起点相对入口。父级时长包含子调用，不能相加。</p>';
    }

    function draw() {
      const visible = rows.filter(row => matches([row.observation_id,row.listener,row.pipeline_id,row.status,row.method,
        ...list(row.hops).map(h => h.pipeline)],query.value));
      const selected = chosen ? visible.find(row => key(row) === chosen) : visible[0];
      if (selected) chosen = key(selected);
      $('traceList').innerHTML = visible.map(row => '<button data-sample="'+esc(key(row))+'" aria-pressed="'+(key(row)===chosen)+
        '"><span><b class="'+(row.status>=400?'trace-error':'trace-ok')+'">'+esc(row.status)+'</b> '+esc(row.method)+
        '</span><b>'+esc(duration(row))+'</b><strong>'+esc(row.listener+' / '+(row.pipeline_id || '默认处理'))+
        '</strong><small>'+esc(time(row.at_unix))+'</small></button>').join('') || '<p>暂无匹配样本</p>';
      if (!selected && chosen) {
        $('traceDetail').textContent = '选中的样本已过期或被淘汰，请重新选择。';
        return;
      }
      if (!selected) {
        $('traceDetail').innerHTML = '<p>选择具体管线可查看耗时至少 1 ms 的保留请求。窗口内没有样本时，可扩大时间范围或清除筛选。</p>';
        return;
      }
      const path = PipelineExplain.trace(selected);
      $('traceDetail').innerHTML = '<div class="trace-heading"><h3>'+esc(selected.method+' · HTTP '+selected.status)+
        '</h3><b>'+esc(duration(selected))+'</b></div><code>'+esc(selected.observation_id)+'</code><p>'+
        esc(path || selected.listener+' / '+(selected.pipeline_id || '默认处理'))+'</p>'+
        waterfall(selected)+'<h4>阶段耗时汇总</h4><div class="request-sample">'+renderRequestStages(TrafficRequests.stages(selected.stages))+
        '</div><div class="trace-actions"><button class="button primary" data-trace-log>定位应用日志</button>'+
        '<button class="button" data-trace-simulate>用此入口和方法模拟</button></div>';
    }

    async function refresh() {
      const version = ++revision;
      const filter = scope.value, windowSeconds = Number(seconds.value);
      rows = [];
      $('traceList').replaceChildren();
      $('traceDetail').replaceChildren();
      const status = $('traceStatus');
      if (!business?.available) { status.textContent = '当前无法读取业务监听样本，请检查登录和运行时连接。'; return; }
      let details, failure = false;
      if (filter) {
        const [listener,pipeline] = JSON.parse(filter);
        status.textContent = '正在读取路由样本…';
        const params = new URLSearchParams({listener,pipeline,window:windowSeconds,min_ms:1});
        try { details = await loadEndpoint('trace','/admin/http/requests?'+params); }
        catch (_) { failure = true; }
        if (version !== revision) return;
      }
      rows = samples(business.failures, details, filter, windowSeconds, details?.at_unix ?? business.at_unix ?? Date.now()/1000);
      status.textContent = rows.length+' 条保留样本 · '+(failure ? '路由样本读取失败，仅显示已加载的错误。' :
        filter ? '包含最近错误及该路由最近 50 条耗时 ≥ 1 ms 的请求。' :
        '每个监听器最多保留 20 条错误。选择具体管线可查看其他已完成请求。');
      draw();
    }

    function drawLogs() {
      const filtered = logs.filter(row => matches([row.message,row.observation_id,row.pipeline_id,row.request_id,row.trace_id],$('logQuery').value));
      $('logRecords').innerHTML = filtered.map(row => '<article><small>'+esc(time(row.at_unix))+' · '+
        esc([row.level,row.source,row.app_id,row.pipeline_id].filter(Boolean).join(' / '))+'</small><p>'+esc(row.message)+
        '</p><code>'+esc(row.observation_id || row.request_id || '')+'</code></article>').join('') ||
        '<p>当前结果没有匹配记录。日志可能已轮转，旧版本也可能缺少定位编号。</p>';
    }

    async function readLogs() {
      const version = ++logRevision;
      logs = [];
      $('logRecords').replaceChildren();
      $('logStatus').textContent = '读取中…';
      const params = new URLSearchParams({application:$('logApp').value.trim() || '*',source:$('logSource').value,limit:200});
      try {
        const snapshot = await loadEndpoint('logs','/admin/logs?'+params);
        if (version !== logRevision) return;
        logs = list(snapshot.records).slice().reverse();
        $('logStatus').textContent = '已读取最近 '+logs.length+' 条，最多 200 条。'+(snapshot.storage_error?' 部分日志存储不可用。':'');
        drawLogs();
      } catch (_) {
        if (version === logRevision) $('logStatus').textContent = '日志读取失败，请确认已登录且运行时支持应用日志。';
      }
    }

    function update(model) {
      business = model;
      const previous = scope.value;
      const options = model?.routes?.map(r => new Option(r.listener+' / '+r.label, JSON.stringify([r.listener,r.id]))) || [];
      scope.replaceChildren(new Option('全部监听 · 最近错误',''), ...options);
      if (options.some(option => option.value === previous)) scope.value = previous;
      if (!model) {
        revision++; logRevision++;
        logs=[]; rows=[]; chosen='';
        for (const id of ['logRecords','traceList','traceDetail','traceStatus','logStatus']) $(id).replaceChildren();
        $('logFilters').reset();
        $('traceStatus').textContent = '需要已连接且通过认证的运行时。';
        query.value = '';
      } else if (active === 'trace') refresh();
    }

    function open(name) {
      active = name;
      if (name === 'trace') refresh();
      if (name === 'logs') readLogs();
    }

    function simulate(listener, method) {
      const form = $('explainForm');
      selectView('pipeline');
      form.closest('details').open = true;
      form.reset();
      form.elements.namedItem('listener').value = listener;
      form.elements.namedItem('verb').value = method || 'GET';
      form.dispatchEvent(new Event('input'));
      form.elements.namedItem('target').focus();
    }

    scope.onchange = seconds.onchange = () => { chosen = ''; return refresh(); };
    query.oninput = () => { chosen = ''; draw(); };
    $('traceList').onclick = event => {
      const button = event.target.closest('[data-sample]');
      if (button) { chosen = button.dataset.sample; draw(); }
    };
    $('traceDetail').onclick = event => {
      const row = rows.find(item => key(item) === chosen);
      if (!row) return;
      if (event.target.closest('[data-trace-log]')) {
        $('logApp').value = '';
        $('logSource').value = 'request';
        $('logQuery').value = row.observation_id;
        selectView('logs');
      }
      if (event.target.closest('[data-trace-simulate]')) simulate(row.listener,row.method);
    };
    $('logFilters').onsubmit = event => {event.preventDefault(); readLogs();};
    $('logQuery').oninput = drawLogs;
    $('logApp').onkeydown = event => {
      if (event.key === 'Enter') { event.preventDefault(); readLogs(); }
    };
    $('logSource').onchange = readLogs;
    $('reloadLogs').onclick = readLogs;
    $('reloadTraces').onclick = () => $('refresh').click();
    return {update,open,simulate,showRoute(value) {
      scope.value = value;
      query.value = '';
      chosen = '';
      selectView('trace');
    }};
  }
  root.Diagnostics = {samples,intervals,mount};
  if (typeof module === 'object') module.exports = root.Diagnostics;
})(globalThis);
