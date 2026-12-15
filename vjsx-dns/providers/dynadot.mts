import type {Context} from "../core/http.mts";
import {parseResponse} from "../core/http.mts";
import {requireFields} from "../core/provider.mts";
import {byValue, page, relativeName} from "../core/records.mts";
import {dynadotSignature} from "../core/signing.mts";

export type Dynadot = {provider:"dynadot", zone:string, apiKey:string, apiSecret:string};

export function dynadot(cfg: Dynadot, ctx: Context) {
  requireFields(cfg, ["apiKey", "apiSecret"]);
  const path = "/restful/v2/domains/" + cfg.zone + "/records";
  async function call(method: string, body = "") {
    const signature = await dynadotSignature(cfg.apiKey, cfg.apiSecret, path, body);
    const data = parseResponse(await ctx.send("https://api.dynadot.com" + path, method, {
      authorization:"Bearer " + cfg.apiKey, "x-signature":signature, "content-type":"application/json",
      accept:"application/json"
    }, body));
    if (Number(data.code) !== 200) throw Error("Dynadot request failed");
    return data.data;
  }
  return byValue({
    async list(name) {
      const data = await call("GET");
      const glue = data.glue_info;
      if (!glue || (!Array.isArray(glue.dns_main_list) && !Array.isArray(glue.dns_sub_list)))
        throw Error("Expected Dynadot DNS hosting");
      return page(glue.dns_sub_list ?? []).filter(r => r.record_type.toLowerCase() === "txt" &&
        r.sub_host.toLowerCase() === relativeName(name, cfg.zone)).map(r => r.record_value1);
    },
    async change(name, value, add) {
      const dns_sub_list = [{sub_host:relativeName(name, cfg.zone), record_type:"txt", record_value1:value}];
      const payload = add ? {dns_sub_list, add_dns_to_current_setting:true} : {dns_sub_list};
      const result = await call(add ? "POST" : "DELETE", JSON.stringify(payload));
      if (!add && Number(result?.sub_record_removed_count) !== 1)
        throw Error("Dynadot deletion unconfirmed");
    },
  });
}
