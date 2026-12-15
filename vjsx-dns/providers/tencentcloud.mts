import type {Context} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {parseResponse} from "../core/http.mts";
import {complete, recordId, records, relativeName} from "../core/records.mts";
import {tc3} from "../core/signing.mts";

export type TencentCloud = {provider: "tencentcloud", zone: string, secretId: string, secretKey: string};

export function tencentcloud(cfg: TencentCloud, ctx: Context) {
  requireFields(cfg, ["secretId", "secretKey"]);
  const zone = cfg.zone;
  const host = "dnspod.tencentcloudapi.com";
  const {secretId, secretKey} = cfg;
  async function call(action: string, args: object) {
    const body = JSON.stringify({Domain: zone, ...args});
    const headers = await tc3(secretId, secretKey, host, action, body, ctx.now());
    const data = parseResponse(await ctx.send("https://" + host + "/", "POST", headers, body)).Response;
    if (action === "DescribeRecordList" && data?.Error?.Code === "ResourceNotFound.NoDataOfRecord")
      return {RecordList: [], RecordCountInfo: {TotalCount: 0}};
    if (!data?.RequestId || data.Error) throw Error("DNSPod request failed");
    return data;
  }
  return records({
    async list(name) {
      const data = await call("DescribeRecordList", {SubDomain: relativeName(name, zone), RecordType: "TXT", Limit: 100});
      return complete(data.RecordList, data.RecordCountInfo?.TotalCount)
        .filter(r => r.Name.toLowerCase() === relativeName(name, zone) && r.Type === "TXT")
        .map(r => ({id: recordId(r.RecordId), value: r.Value}));
    },
    async add(name, value) {
      const data = await call("CreateRecord", {SubDomain: relativeName(name, zone), RecordType: "TXT", RecordLine: "默认", Value: value});
      return recordId(data.RecordId);
    },
    async remove(id) {
      if (!Number.isSafeInteger(Number(id))) throw Error("Invalid DNSPod record ID");
      await call("DeleteRecord", {RecordId: Number(id)});
    },
  });
}
