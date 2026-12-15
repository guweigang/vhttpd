import type {ProviderApi, RecordHandle} from "./provider.mts";

type Row = {id: string, value: string};
type Api = {
  list(name: string): Promise<Row[]>,
  add(name: string, value: string): Promise<string>,
  remove(id: string): Promise<void>
};

export function recordId(id: unknown): string {
  if (typeof id === "number" && Number.isSafeInteger(id)) return String(id);
  if (typeof id === "string" && /^[a-zA-Z0-9_-]+$/.test(id)) return id;
  throw Error("Missing or invalid DNS record ID");
}

export function complete(rows: unknown, total: number) {
  if (!Array.isArray(rows) || total !== rows.length) throw Error("Incomplete DNS record list");
  return rows;
}

export function relativeName(name: string, zone: string) {
  return name === zone ? "@" : name.slice(0, -zone.length - 1);
}

export function records(api: Api): ProviderApi {
  return {
    async present(name: string, value: string) {
      if ((await api.list(name)).some(r => r.value === value)) return {created: false};
      return {created: true, id: await api.add(name, value)};
    },
    async cleanup(h: RecordHandle) {
      const id = recordId(h.id);
      const row = (await api.list(h.name)).find(r => r.id === id);
      if (!row) return;
      if (row.value !== h.value) throw Error("DNS record changed since creation");
      await api.remove(id);
    },
  };
}

// Never make a mutation based on a partial listing.
export function page(rows: unknown): any[] {
  if (!Array.isArray(rows)) throw Error("Invalid DNS record list");
  return rows;
}

export async function pages(read: (cursor: number) => Promise<{rows: any[], next?: number | null}>, start: number) {
  const result: any[] = [];
  const seen = new Set<number>();
  let cursor = start;
  while (Number.isSafeInteger(cursor) && cursor >= 0 && !seen.has(cursor) && seen.size < 100) {
    seen.add(cursor);
    const {rows, next} = await read(cursor);
    result.push(...page(rows));
    if (next == null) return result;
    if (!rows.length) break;
    cursor = next;
  }
  throw Error("Incomplete DNS record list");
}

// For APIs that match a single TXT record by owner and exact value instead of ID.
export function byValue(api: {
  list(name: string): Promise<string[]>,
  change(name: string, value: string, add: boolean): Promise<void>
}): ProviderApi {
  return {
    async present(name, value) {
      if ((await api.list(name)).includes(value)) return {created:false};
      await api.change(name, value, true);
      return {created:true};
    },
    async cleanup({name, value}) {
      const count = (await api.list(name)).filter(v => v === value).length;
      if (count > 1) throw Error("Ambiguous DNS record");
      if (count) await api.change(name, value, false);
    },
  };
}
