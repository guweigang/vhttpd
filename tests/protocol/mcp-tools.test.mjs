import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";

test("VJSX tools/list forwards only explicit boolean readOnlyHint values", async () => {
  const source = readFileSync(new URL("../../src/inproc_vjsx_http_facade.js", import.meta.url), "utf8");
  const dispatch = runInNewContext(source + "\nvhttpdMcpDispatch", {});
  const ctx = {
    req: {body: JSON.stringify({jsonrpc:"2.0", method:"tools/list", id:1})},
    json: value => JSON.parse(JSON.stringify(value))
  };
  const reply = await dispatch(ctx, () => ({tools:{
    read: {annotations:{readOnlyHint:true, internal:"private"}},
    write: {annotations:{readOnlyHint:false}},
    invalid: {annotations:{readOnlyHint:"true"}},
    legacy: {}
  }}));
  const [read, write, invalid, legacy] = reply.result.tools;
  assert.deepEqual(read.annotations, {readOnlyHint:true});
  assert.deepEqual(write.annotations, {readOnlyHint:false});
  assert.equal(invalid.annotations, undefined);
  assert.equal(legacy.annotations, undefined);
});
