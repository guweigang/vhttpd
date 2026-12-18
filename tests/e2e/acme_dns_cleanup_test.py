"""Test Cloudflare cleanup recovery across two isolated VJSX processes, without network."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]

RUNNER = r"""
import {jobs} from "./acme.mts";
import * as fs from "node:fs";
const dir = process.cwd();
const name = "_acme-challenge.example.test";
const ca = "https://ca.test";
const records = "https://api.cloudflare.com/client/v4/zones/" + "1".repeat(32) + "/dns_records";
const pending = dir + "/dns-cleanup.json";
const restarting = fs.existsSync(pending);
let value = restarting ? JSON.parse(fs.readFileSync(pending, "utf8")).value : "";
let deleted = false;
let rejected = false;
let validated = false;
const errors = [];
const runtime = {
  credentials(alias) { if (alias === "dns") return {token:"test-key"}; },
  moduleRoot: dir,
  tls: {canActivate: () => true, targets: () => ({"*.example.test": {cert: dir + "/site.pem", key: dir + "/site.pem"}})},
  sessionStore: () => ({get: () => restarting ? Date.now() + 60000 : 0, set() {}}),
  error(...args) { errors.push(args.join(" ")); },
  async httpFetch({url, method, body, headers}) {
    function reply(data, status=200, location="") {
      return {ok:true, status, body:JSON.stringify(data), headers:{"replay-nonce":"nonce",location}};
    }
    if (url === ca + "/dir") return reply({newNonce:ca+"/nonce",newAccount:ca+"/account",newOrder:ca+"/order"});
    if (url === ca + "/nonce") return reply({});
    if (url === ca + "/account") return reply({},201,ca+"/acct");
    if (url === ca + "/order") return reply({authorizations:[ca+"/auth"]},201,ca+"/status");
    if (url === ca + "/auth") return reply({identifier:{type:"dns",value:"example.test"},wildcard:true,
      status:"pending",challenges:[{type:"dns-01",token:"abc",url:ca+"/challenge"}]});
    if (url.startsWith(records) && headers.authorization === "Bearer test-key") {
      if (method === "GET") {
        const result = [{id:"unrelated",name,type:"TXT",content:"other"}];
        if (value) result.push({id:"owned",name,type:"TXT",content:value});
        return reply({success:true,result,result_info:{total_count:result.length}});
      }
      if (method === "POST" && !restarting) {
        value = JSON.parse(body).content;
        return reply({success:true,result:{id:"owned"}});
      }
      if (method === "DELETE" && url === records + "/owned") {
        if (!restarting) { rejected = true; return reply({},503); }
        deleted = true;
        return reply({success:true});
      }
    }
    if (url === "https://resolver.test/query?name=" + name + "&type=TXT")
      return reply({Status:0,Answer:[{name,type:16,data:JSON.stringify(value)}]});
    if (url === ca + "/challenge" && fs.existsSync(pending)) {
      validated = true;
      return reply({},400);
    }
    throw Error("unexpected request");
  }
};
await jobs.renew(runtime);
if (restarting) {
  if (!deleted || fs.existsSync(pending) || errors.length) throw Error("cleanup recovery failed: " + errors);
} else if (!validated || !rejected || !fs.existsSync(pending) ||
    !errors.some(e => e.includes("HTTP 400")) || !errors.some(e => e.includes("cleanup pending"))) {
  throw Error("challenge or cleanup failure not handled: " + errors);
}
"""


REACTIVATE = r"""
import {jobs} from "./acme.mts";
const pem = process.cwd() + "/site.pem";
const state = new Map();
let attempts = 0, requests = 0;
const runtime = {
  credentials(alias) { if (alias === "dns") return {token:"test-key"}; },
  moduleRoot: process.cwd(),
  tls: {
    canActivate: () => true,
    targets: () => ({"*.example.test": {cert:pem, key:pem}}),
    activate() {
      if (++attempts === 1) throw Error("tls_listener_activation_timeout");
    }
  },
  httpFetch() { requests++; throw Error("unexpected external request"); },
  sessionStore: () => state,
  error() {}
};
runtime.tls.canActivate = () => false;
await jobs.renew(runtime);
if (attempts || requests) throw Error("renewal before TLS listener startup");
runtime.tls.canActivate = () => true;
await jobs.renew(runtime);
await jobs.renew(runtime);
await jobs.renew(runtime);
if (attempts !== 2 || requests !== 0 || !state.get("activated")) throw Error("unexpected renewal");

// Expanding a wildcard-only certificate to include the apex requires issuance.
// Duplicate wildcard authorizations must be rejected before any DNS mutation.
state.clear();
const group = {cert:pem, key:pem, hosts:["*.example.test", "example.test"]};
runtime.tls.targets = () => ({"example.test":group, "*.example.test":group});
const ca = "https://ca.test";
const problems = [];
let orders = 0, auths = 0, unexpected = 0;
runtime.error = (...args) => problems.push(args.join(" "));
runtime.httpFetch = async ({url}) => {
  const reply = data => ({ok:true,status:200,body:JSON.stringify(data),headers:{"replay-nonce":"n"}});
  if (url === ca + "/dir") return reply({newNonce:ca+"/nonce",newOrder:ca+"/order"});
  if (url === ca + "/nonce") return reply({});
  if (url === ca + "/order") {
    orders++;
    return reply({authorizations:[ca+"/one", ca+"/two"]});
  }
  if (url === ca + "/one" || url === ca + "/two") {
    auths++;
    return reply({identifier:{type:"dns",value:"example.test"},wildcard:true,status:"pending",
      challenges:[{type:"dns-01",token:"a",url:ca+"/challenge"}]});
  }
  unexpected++;
  throw Error("unexpected request");
};
await jobs.renew(runtime);
if (attempts !== 2 || orders !== 1 || auths !== 2 || unexpected ||
    !problems.some(e => e.includes("duplicate ACME authorization"))) {
  throw Error("invalid SAN group handling: " + problems);
}
"""


def main():
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        shutil.copy(ROOT / "src/builtin_vjsx/acme.mts", folder)
        shutil.copytree(ROOT / "vjsx-dns", folder / "vjsx-dns")
        config = dict(state_dir=".", listener="https", challenge="dns-01", directory="https://ca.test/dir",
                      dns_provider="cloudflare", dns_credentials="test", dns_zone="example.test", dns_resources=json.dumps({"zoneId":"1"*32}),
                      dns_resolver_url="https://resolver.test/query")
        (folder / "acme-config.mjs").write_text("export default " + json.dumps(config))
        (folder / "runner.mts").write_text(RUNNER)
        for _ in range(2):
            subprocess.run(["vjsx", "run", "-r", "node", "runner.mts"], cwd=folder, check=True, timeout=15)
        assert not (folder / "dns-cleanup.json").exists()
        print("PASS failed authorization, failed cleanup, restart and targeted TXT deletion")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3",
                        "-subj", "/CN=*.example.test", "-addext", "subjectAltName=DNS:*.example.test",
                        "-keyout", "key.pem", "-out", "site.pem"], cwd=folder, check=True, capture_output=True)
        pem = folder / "site.pem"
        pem.write_bytes(pem.read_bytes() + (folder / "key.pem").read_bytes())
        pem.chmod(0o600)
        (folder / "retry.mts").write_text(REACTIVATE)
        subprocess.run(["vjsx", "run", "-r", "node", "retry.mts"], cwd=folder, check=True, timeout=15)
        print("PASS activation retry, incomplete SAN replacement and duplicate authorization rejection")


if __name__ == "__main__":
    main()
