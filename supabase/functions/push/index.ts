// 하이바 휴대폰 알림 보내기: 서버(51번 SQL)가 부르면 보낼 목록을 가져와 각 기기의 알림 주소로 보낸다.
// 서버가 아닌 곳에서 부르면 목록을 받지 못해 아무 일도 하지 않는다. 그래서 이 기능은 Verify JWT를 끄고 배포한다.
// 알림 열쇠는 처음 불렸을 때 여기서 만들어 서버의 Vault에 넣는다. 파일이나 화면에는 적지 않는다.
const base = Deno.env.get("SUPABASE_URL")!, admin = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const site = "https://hiba-safety.github.io";

const enc = new TextEncoder();
const b64 = (b: ArrayBuffer | Uint8Array) =>
  btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const raw = (s: string) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));
const join = (...a: Uint8Array[]) => {
  const o = new Uint8Array(a.reduce((n, x) => n + x.length, 0));
  let i = 0;
  for (const x of a) { o.set(x, i); i += x.length; }
  return o;
};

async function rpc(name: string, body: unknown) {
  const r = await fetch(`${base}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: { apikey: admin, Authorization: `Bearer ${admin}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const t = await r.text();
  if (!r.ok) throw new Error(`${name} ${r.status} ${t}`);
  return t ? JSON.parse(t) : null;
}

const EC = { name: "ECDH", namedCurve: "P-256" }, ES = { name: "ECDSA", namedCurve: "P-256" };

async function hkdf(salt: Uint8Array, ikm: Uint8Array, info: Uint8Array, len: number) {
  const k = await crypto.subtle.importKey("raw", ikm, "HKDF", false, ["deriveBits"]);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: "HKDF", hash: "SHA-256", salt, info }, k, len * 8));
}

// RFC 8291: 그 기기만 풀 수 있게 잠근다. 가운데의 알림 회사는 내용을 볼 수 없다
async function seal(text: string, p256dh: string, auth: string) {
  const their = raw(p256dh), mine = await crypto.subtle.generateKey(EC, true, ["deriveBits"]) as CryptoKeyPair;
  const pub = new Uint8Array(await crypto.subtle.exportKey("raw", mine.publicKey));
  const theirKey = await crypto.subtle.importKey("raw", their, EC, false, []);
  const secret = new Uint8Array(await crypto.subtle.deriveBits({ name: "ECDH", public: theirKey }, mine.privateKey, 256));
  const ikm = await hkdf(raw(auth), secret, join(enc.encode("WebPush: info\0"), their, pub), 32);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const cek = await hkdf(salt, ikm, enc.encode("Content-Encoding: aes128gcm\0"), 16);
  const nonce = await hkdf(salt, ikm, enc.encode("Content-Encoding: nonce\0"), 12);
  const key = await crypto.subtle.importKey("raw", cek, "AES-GCM", false, ["encrypt"]);
  const body = await crypto.subtle.encrypt({ name: "AES-GCM", iv: nonce }, key, join(enc.encode(text), new Uint8Array([2])));
  return join(salt, new Uint8Array([0, 0, 16, 0, pub.length]), pub, new Uint8Array(body));
}

Deno.serve(async (req) => {
  const reply = (status: number, body: unknown) =>
    new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
  const t = req.headers.get("x-hiba-push") ?? "";
  if (req.method !== "POST" || !/^[0-9a-f]{64}$/.test(t)) return reply(403, { error: "not allowed" });
  try {
    let box = await rpc("push_take", { t });
    if (!box) return reply(403, { error: "not allowed" });
    if (!box.pub || !box.key) {
      const k = await crypto.subtle.generateKey(ES, true, ["sign"]) as CryptoKeyPair;
      const pub = b64(await crypto.subtle.exportKey("raw", k.publicKey));
      await rpc("push_key", { t, pub, key: JSON.stringify(await crypto.subtle.exportKey("jwk", k.privateKey)) });
      box = await rpc("push_take", { t }); // 동시에 두 번 불렸으면 먼저 넣은 열쇠를 쓴다
    }
    if (!box.jobs.length) return reply(200, { sent: 0 });

    const jwk = JSON.parse(box.key);
    const key = await crypto.subtle.importKey("jwk", { kty: jwk.kty, crv: jwk.crv, x: jwk.x, y: jwk.y, d: jwk.d }, ES, false, ["sign"]);
    const passes = new Map<string, Promise<string>>();
    const pass = (aud: string) => {
      if (!passes.has(aud)) {
        passes.set(aud, (async () => {
          const j = (o: unknown) => b64(enc.encode(JSON.stringify(o)));
          const s = `${j({ typ: "JWT", alg: "ES256" })}.${j({ aud, exp: Math.floor(Date.now() / 1000) + 36000, sub: site })}`;
          return `${s}.${b64(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, enc.encode(s)))}`;
        })());
      }
      return passes.get(aud)!;
    };

    const done: [number, number][] = [];
    let i = 0;
    const work = async () => {
      while (i < box.jobs.length) {
        const x = box.jobs[i++];
        try {
          const r = await fetch(x.e, {
            method: "POST",
            redirect: "manual",
            signal: AbortSignal.timeout(8000),
            headers: {
              Authorization: `vapid t=${await pass(new URL(x.e).origin)}, k=${box.pub}`,
              "Content-Encoding": "aes128gcm",
              "Content-Type": "application/octet-stream",
              TTL: "28800",
              Urgency: "high",
              Topic: `hiba-${x.m.k}`,
            },
            body: await seal(JSON.stringify(x.m), x.p, x.a),
          });
          const why = (await r.text()).slice(0, 200);
          if (!r.ok) console.error("push", x.id, r.status, why);
          done.push([x.id, r.status]);
        } catch (e) {
          console.error("push", x.id, String(e));
          done.push([x.id, 0]);
        }
      }
    };
    await Promise.all(Array.from({ length: 10 }, work));
    await rpc("push_done", { t, r: done });
    return reply(200, { sent: done.filter((d) => d[1] >= 200 && d[1] < 300).length });
  } catch (e) {
    console.error(String(e));
    return reply(500, { error: "failed" });
  }
});
