const test = require('node:test');
const assert = require('node:assert/strict');
const {parseHeaders, describe, trace} = require('../../admin/ui/pipeline-explain.js');

test('Explain handles multiline headers without silently overwriting values', () => {
  const headers = parseHeaders('X-Client: demo\r\nX-Ref: a:b\n');
  assert.deepEqual({...headers}, {'x-client': 'demo', 'x-ref': 'a:b'});
  for (const invalid of ['Host: other', 'X: a\nx: b', 'bad', 'bad name: x']) {
    assert.throws(() => parseHeaders(invalid));
  }
});

test('Explain labels policy stops separately from adapter selection', () => {
  assert.equal(describe({result: 'required_header', field: 'x-client', status: 403,
    egress: 'adapter:orders'}), '必需请求头缺失或不符合要求 · x-client · HTTP 403');
  assert.match(describe({result:'matched',engine:'api',kind:'proxy',egress:'adapter:api'}), /engine:api \(proxy\)/);
});

test('observed hops preserve entry and downstream order without inferring missing samples', () => {
  assert.equal(trace({}), '');
  assert.equal(trace({hops:[{listener:'edge',pipeline:'orders'},{listener:'api',pipeline:'show'}],
    rejection:'body_limit'}), 'edge / orders → api / show → 请求体超过大小限制');
});
