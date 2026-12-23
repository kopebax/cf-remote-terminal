// CF Remote Terminal: the complete Cloudflare Worker in one file.
// Generated from frontend/ by `cf-remote-terminal bundle`. Do not edit by hand.
// Paste it into the Cloudflare dashboard: Workers & Pages > your Worker > Edit code.

const ASSETS = __ASSETS__;

const SECURITY_HEADERS = {
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
  "Content-Security-Policy": [
    "default-src 'none'",
    "script-src 'self' https://cdn.jsdelivr.net",
    "style-src 'self' 'unsafe-inline' https://cdn.jsdelivr.net",
    "font-src 'self'",
    "img-src 'self' data:",
    "connect-src wss: ws://localhost:* ws://127.0.0.1:*",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'"
  ].join("; ")
};

const decode = (asset) =>
  asset.base64 ? Uint8Array.from(atob(asset.body), (c) => c.charCodeAt(0)) : asset.body;

// The optional BACKEND_URL variable of the Worker makes the page connect by itself.
const backend = (env) => {
  try { return new URL(env.BACKEND_URL).origin; } catch { return ""; }
};

export default {
  async fetch(request, env = {}) {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method not allowed", { status: 405, headers: { Allow: "GET, HEAD", ...SECURITY_HEADERS } });
    }

    const { pathname } = new URL(request.url);
    const asset = Object.hasOwn(ASSETS, pathname) ? ASSETS[pathname] : null;
    if (!asset) {
      return new Response("Not found", { status: 404, headers: { "Content-Type": "text/plain", ...SECURITY_HEADERS } });
    }

    const body = pathname === "/" ? asset.body.replace("__BACKEND__", backend(env)) : decode(asset);
    return new Response(request.method === "HEAD" ? null : body, {
      headers: {
        "Content-Type": asset.type,
        "Cache-Control": pathname === "/" ? "no-store" : "private, max-age=86400",
        ...SECURITY_HEADERS
      }
    });
  }
};
