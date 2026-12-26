// Cloudflare Worker with an Analytics Engine binding named EVENTS. Only store allowlisted
// details and versions. Discard all other fields, including identifiers and request headers.
export function visitsWorker(sections = [], downloads = ["windows", "mac", "linux"]) {
  const details = { view: [""], scroll: sections, download: downloads };
  return {
    async fetch(request, env) {
      if (new URL(request.url).pathname !== "/event") return new Response("Not found", { status: 404 });
      if (request.method !== "POST") return new Response(null, { status: 405, headers: { Allow: "POST" } });
      if (request.headers.get("Sec-Fetch-Site") !== "same-origin") return new Response(null, { status: 403 });
      const length = request.headers.get("Content-Length");
      if (length === null || !/^\d{1,3}$/.test(length) || Number(length) > 200) {
        return new Response(null, { status: 413 });
      }

      let data;
      try {
        data = await request.json();
      } catch {
        return new Response(null, { status: 400 });
      }
      const { event, detail = "", version = "" } = data ?? {};
      const known = typeof event === "string" && Object.hasOwn(details, event) && details[event].includes(detail);
      if (!known || typeof version !== "string" || !/^[\w.-]{0,32}$/.test(version)) return new Response(null, { status: 400 });

      env.EVENTS.writeDataPoint({ indexes: [event], blobs: [event, detail, version] });
      return new Response(null, { status: 204 });
    }
  };
}
