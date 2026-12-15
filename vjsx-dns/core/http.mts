export type Context = {
  now: () => Date, nonce: () => string,
  send: (url: string, method: string, headers: Record<string,string>, body?: string) => Promise<string>
};
export type Options = {
  fetch: (url: string, init: RequestInit) => Promise<{status: number, text(): Promise<string>}>,
  now?: () => Date, nonce?: () => string
};

export function fromRuntime(runtime: {
  httpFetch(input: object): Promise<{ok: boolean, status: number, body: string} | undefined>
}): Options {
  return {
    async fetch(url, init) {
      const res = await runtime.httpFetch({url, method: init.method, headers: init.headers,
        body: init.body ?? "", redirect: "manual", timeoutMs: 12000});
      if (!res?.ok) throw Error("DNS transport unavailable");
      return {status: res.status, text: async () => res.body};
    },
  };
}

export function parseResponse(raw: string) {
  try { return JSON.parse(raw); }
  catch { throw Error("Invalid DNS API response"); }
}

export function createContext(provider: string, options: Options): Context {
  const request = options.fetch;
  return {
    now: options.now ?? (() => new Date()),
    nonce: options.nonce ?? (() => crypto.randomUUID()),
    async send(url, method, headers, body) {
      const controller = new AbortController();
      const timer = setTimeout(() => controller.abort(), 12000);
      let status = 0;
      try {
        const res = await request(url, {method, headers, body: body || undefined,
          redirect: "manual", signal: controller.signal});
        status = res.status;
        if (status >= 200 && status < 300) return await res.text();
      } catch {
        throw Error(provider + " transport failed");
      } finally {
        clearTimeout(timer);
      }
      throw Error(provider + " HTTP " + status);
    },
  };
}

export async function sendJSON(ctx: Context, url: string, method: string, headers: Record<string,string>, data?: object) {
  const raw = await ctx.send(url, method, {...headers, "content-type":"application/json"}, JSON.stringify(data));
  return raw ? parseResponse(raw) : null;
}
