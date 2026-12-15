import type {DNSConfig} from "../index.mts";

export type RecordHandle = {
  provider: DNSConfig["provider"], zone: string, name: string, value: string,
  created: boolean, id?: string, lifecycle?: "rolling"
};
export interface DNSProvider {
  present(name: string, value: string): Promise<RecordHandle>;
  cleanup(handle: RecordHandle): Promise<void>;
}

export interface ProviderApi {
  present(name: string, value: string): Promise<Pick<RecordHandle, "created" | "id" | "lifecycle">>;
  cleanup(handle: RecordHandle): Promise<void>;
}

export function requireFields(config: Record<string, unknown>, fields: string[]) {
  for (const field of fields) {
    const value = config[field];
    if (typeof value !== "string" || !value.trim() || /[\r\n]/.test(value)) throw Error("Invalid DNS option " + field);
  }
}

function valid(name: string) {
  return name.length <= 253 && name.split(".").every(
    label => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label));
}

export function normalizeZone(zone: string) {
  requireFields({zone}, ["zone"]);
  const normalized = zone.toLowerCase().replace(/\.$/, "");
  if (!valid(normalized)) throw Error("Invalid DNS zone");
  return normalized;
}

export function bindProvider(config: DNSConfig, api: ProviderApi): DNSProvider {
  const {provider, zone} = config;
  function check(name: string, value: string) {
    const prefix = "_acme-challenge.";
    const domain = name.slice(prefix.length);
    if (!name.startsWith(prefix) || name.length > 253 || !valid(domain) ||
        (domain !== zone && !domain.endsWith("." + zone))) throw Error("Invalid DNS-01 owner");
    if (typeof value !== "string" || !/^[\w-]{43}$/.test(value)) throw Error("Expected DNS-01 SHA-256 value");
  }
  return {
    async present(fqdn, value) {
      const name = fqdn.toLowerCase().replace(/\.$/, "");
      check(name, value);
      return {provider, zone, name, value, ...await api.present(name, value)};
    },
    async cleanup(handle) {
      if (handle.provider !== provider || handle.zone !== zone) throw Error("DNS handle target mismatch");
      check(handle.name, handle.value);
      if (handle.created === true) await api.cleanup(handle);
    },
  };
}
