import key from "./public-key.pem";

const publicKeyPath = "/.well-known/appspecific/com.tesla.3p.public-key.pem";
const callback = "/oauth/tesla/callback";
const headers = {
  "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
  "X-Robots-Tag": "noindex, nofollow",
  "Cache-Control": "no-store",
  "Strict-Transport-Security": "max-age=31536000",
};

function page(title, text) {
  return `<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Atrium Drive</title>
<style>:root{color-scheme:light dark;font:17px/1.55 system-ui}body{margin:0}main{max-width:32rem;margin:18vh auto;padding:1.5rem}h1{font-size:2rem;letter-spacing:-.04em;line-height:1.1}p{opacity:.83}</style>
<main><h1>${title}</h1><p>${text}</p></main></html>`;
}

export default {
  fetch(request) {
    const url = new URL(request.url);
    function reply(body, status = 200, extra = {}) {
      return new Response(request.method === "HEAD" ? null : body, {status, headers: {...headers, ...extra}});
    }
    if (url.protocol !== "https:") return reply("Not found", 404);
    if (!["GET", "HEAD"].includes(request.method)) return reply("Method not allowed", 405, {Allow: "GET, HEAD"});
    if (url.pathname === publicKeyPath) {
      return reply(key, 200, {"Content-Type":"text/plain; charset=utf-8"});
    }
    const html = {"Content-Type":"text/html; charset=utf-8"};
    if (url.pathname === "/") {
      return reply(page("Atrium Drive", "An independent iPhone companion for TeslaMate. Connect your vehicle from the Controls screen in the app."), 200, html);
    }
    if (url.pathname === callback) {
      // The active iOS authentication session consumes this one-time code.
      // Neither redirects supplied by callers nor arbitrary parameters are forwarded.
      const q = url.searchParams;
      const codes = q.getAll("code");
      const states = q.getAll("state");
      if (request.method === "GET" && states.length === 1 && /^[a-zA-Z0-9_-]{43}$/.test(states[0])) {
        const destination = new URL("atriumdrive://fleet/callback");
        destination.searchParams.set("state", states[0]);
        if (codes.length === 1 && /^[!-~]{1,4096}$/.test(codes[0]) && !q.has("error")) {
          destination.searchParams.set("code", codes[0]);
        } else {
          destination.searchParams.set("error", "cancelled");
        }
        return reply(null, 303, {Location: destination.href});
      }
      if (url.search) return reply(null, 303, {Location: url.pathname});
      return reply(page("Atrium Drive", "Start sign-in from the Controls screen in Atrium Drive. You can close this page."), 200, html);
    }
    if (url.pathname === "/oauth/callback") return reply(null, 303, {Location: callback});
    return reply("Not found", 404);
  }
};
