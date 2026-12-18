const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const {intervals, samples, mount} = require('../../admin/ui/diagnostics.js');

test('navigation has one destination per page and credits Bullsoft.org', () => {
  const html = fs.readFileSync('admin/ui/index.html', 'utf8');
  const views = [...html.matchAll(/<section id="view-([^"]+)"/g)].map(m=>m[1]);
  const buttons = [...html.matchAll(/<button data-view="([^"]+)"/g)].map(m=>m[1]);
  assert.deepEqual(views.sort(), buttons.sort());
  assert.equal(new Set(views).size, views.length);
  assert.match(html,/© Bullsoft\.org/);
});

test('only real nested timings become bars, including microsecond errors', () => {
  const root = {start_us:0,duration_us:400};
  const api = {start_us:100,duration_us:250};
  const row = {duration_us:400, hops:[root, api]};
  assert.deepEqual(intervals(row).map(bar=>[bar.offset,bar.width]),[[0,100],[25,62.5]]);
  for (const hops of [[],[{}],[root,{}],[api],[root,api,{start_us:90,duration_us:2}],
    [root,{start_us:70,duration_us:400}],[root,{start_us:60,duration_us:-1}]]) {
    assert.deepEqual(intervals({...row,hops}),[]);
  }
  assert.deepEqual(intervals({duration_ms:1,hops:row.hops}),[]);
});

test('route sample merge isolates listener, route, time and duplicate error IDs', () => {
  const item = {listener:'edge',pipeline_id:'api',observation_id:'one',at_unix:99,status:403};
  const errors = [item,{...item,listener:'other'},{...item,at_unix:10,observation_id:'old'}];
  const detail = {listener:'edge',pipeline:'api',window_seconds:60,
    requests:[{request:item},{request:{...item,observation_id:'two',status:200}}]};
  const filter = JSON.stringify(['edge','api']);
  assert.equal(samples(errors,detail,'',60,100).length,2);
  assert.equal(samples(errors,detail,filter,60,100).length,2);
  assert.deepEqual(samples([],detail,JSON.stringify(['other','api']),60,100),[]);
  assert.deepEqual(samples([],detail,filter,300,100),[]);
});

test('late replies cannot overwrite a newer route or restore logs after sign-out', async t => {
  const fields = new Map();
  function $(id) {
    if (!fields.has(id)) fields.set(id, {value:'', innerHTML:'',reset(){},
      replaceChildren(){this.innerHTML='';},set textContent(value){this.innerHTML=value;}});
    return fields.get(id);
  }
  const previous = global.Option;
  global.Option = class {constructor(label,value){this.value=value;}};
  t.after(()=>{global.Option=previous;});
  const replies = [];
  const ui = mount({$,esc:String,loadEndpoint:()=>new Promise(resolve=>replies.push(resolve))});
  ui.update({available:true,routes:[],failures:[]});
  $('traceWindow').value='60';
  $('traceRoute').value='["a","one"]';
  const first = $('traceRoute').onchange();
  $('traceRoute').value='["b","two"]';
  const second = $('traceRoute').onchange();
  replies[1]({listener:'b',pipeline:'two',at_unix:100,window_seconds:60,requests:[]});
  await second;
  const status = $('traceStatus').innerHTML;
  replies[0]({listener:'a',pipeline:'one',window_seconds:60,at_unix:100,requests:[{request:{at_unix:98,pipeline_id:'one',observation_id:'old'}}]});
  await first;
  assert.equal($('traceStatus').innerHTML,status);
  assert.doesNotMatch($('traceList').innerHTML,/old/);
  const loading = $('reloadLogs').onclick();
  ui.update(null);
  replies[2]({records:[{message:'stale'}]});
  await loading;
  assert.equal($('logRecords').innerHTML,'');
});

test('each view has a labelled heading and navigation target with unique IDs', () => {
  const html = fs.readFileSync('admin/ui/index.html', 'utf8');
  const ids = [...html.matchAll(/\sid="([^"]+)"/g)].map(m => m[1]);
  assert.equal(new Set(ids).size, ids.length);
  assert.equal(html.match(/<h1\b/g).length, 1);
  const pages = [...html.matchAll(/<section id="view-([\w-]+)"[^>]*aria-labelledby="([^"]+)">([\s\S]*?)<\/section>/g)];
  assert.equal(pages.length, html.match(/<section\b/g).length);
  for (const [,id,label,body] of pages) {
    assert.ok(html.includes('data-view="'+id+'" aria-controls="view-'+id+'"'));
    assert.equal(body.match(/<h2\b/g)?.length,1,id);
    assert.ok(body.includes('<h2 class="section-title" id="'+label+'">'),id);
  }
  assert.match(html, /href="https:\/\/vhttpd\.dev\/"[^>]*>官网 <span aria-hidden="true">↗<\/span>/);
  for (const link of ['https://vhttpd.dev/','https://bullsoft.org/']) {
    assert.ok(html.includes('href="'+link+'" target="_blank" rel="noopener noreferrer"'));
  }
});
