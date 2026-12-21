// demo.roomcode.dev: the web export of the sample. Static assets serve everything except the
// engine binary (index.wasm, ~40 MB), which is over the 25 MiB static-asset limit and lives in R2.
export interface Env {
  ASSETS: Fetcher;
  DEMO: R2Bucket;
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const url = new URL(req.url);
    if (url.pathname === "/index.wasm") {
      const obj = await env.DEMO.get("index.wasm");
      if (!obj) return new Response("engine not uploaded", { status: 404 });
      const h = new Headers();
      obj.writeHttpMetadata(h);
      h.set("etag", obj.httpEtag);
      h.set("Content-Type", "application/wasm");
      h.set("Cache-Control", "public, max-age=3600");
      return new Response(obj.body, { headers: h });
    }
    return env.ASSETS.fetch(req);
  },
};
