// 하이바 계정 관리: 본사 안전팀만 직원 계정을 만들고(가입 신청 수락 포함) 비밀번호를 새로 정한다.
// 현장 근로자 계정은 본사가 수락을 맡긴 현장 직원이 자기 현장에서 만든다. 지우는 것은 본사도 할 수 있다. 할 수 있는지는 서버 함수 worker_*(68번 SQL)가 정한다.
// 비밀 키는 Supabase가 이 기능 안에만 넣어 주며, 여기에 적지 않는다.
import { createClient } from "npm:@supabase/supabase-js@2";

const sites = ["https://hiba-safety.github.io"];
const cors = {
  "Vary": "Origin",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

Deno.serve(async (req) => {
  const from = req.headers.get("Origin") ?? "";
  const head = { ...cors, "Access-Control-Allow-Origin": sites.includes(from) ? from : sites[0] };
  const reply = (status: number, body: unknown) =>
    new Response(JSON.stringify(body), { status, headers: { ...head, "Content-Type": "application/json" } });
  if (req.method === "OPTIONS") return new Response("ok", { headers: head });
  try {
    const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer /, "");
    const { data: { user } } = await db.auth.getUser(jwt);
    if (!user) return reply(401, { error: "다시 로그인해 주세요" });
    const { data: boss } = await db.from("profiles").select("role, active").eq("id", user.id).maybeSingle();
    if (!boss?.active) return reply(403, { error: "본사 안전팀만 할 수 있습니다" });

    const b = await req.json();
    const uuid = /^[0-9a-f-]{36}$/;
    if (b.action === "waccept") {
      const id = String(b.id ?? ""), site = String(b.site ?? "");
      if (!uuid.test(id)) return reply(400, { error: "없는 신청입니다" });
      const { data: s, error: e1 } = await db.rpc("worker_take", { u: user.id, i: id, t: site });
      if (e1) throw e1;
      if (!s) return reply(403, { error: "이미 처리했거나 수락할 수 없는 신청입니다" });
      const { data, error } = await db.auth.admin.createUser({ email: `${s.login}@hiba.local`, password_hash: s.hash, email_confirm: true });
      if (error) {
        console.error(error);
        return reply(400, { error: error.code === "email_exists" ? "이미 있는 아이디입니다. 거절한 뒤 다른 아이디로 다시 신청받아 주세요" : "계정을 만들지 못했습니다. 잠시 뒤 다시 해 주세요" });
      }
      const { data: ok, error: e2 } = await db.rpc("worker_add", { u: user.id, i: id, t: site, w: data.user.id });
      if (e2 || !ok) {
        if (e2) console.error(e2);
        await db.auth.admin.deleteUser(data.user.id);
        return reply(500, { error: "계정을 만들지 못했습니다" });
      }
      return reply(200, { id: data.user.id, login: s.login });
    }
    if (b.action === "wdrop") {
      const id = String(b.id ?? "");
      if (!uuid.test(id)) return reply(400, { error: "없는 계정입니다" });
      const { data: ok, error: e1 } = await db.rpc("worker_can", { u: user.id, w: id });
      if (e1) throw e1;
      if (!ok) return reply(403, { error: "이미 삭제했거나 삭제할 수 없는 계정입니다" });
      const { error } = await db.auth.admin.deleteUser(id);
      if (error) throw error;
      return reply(200, { ok: true });
    }
    if (boss.role !== 0) return reply(403, { error: "본사 안전팀만 할 수 있습니다" });
    // 가입 신청 수락: 본인이 정한 비밀번호는 바뀐 값(hash)만 옮기고, 역할과 현장은 수락하는 사람이 정한다
    if (b.action === "accept") {
      const id = String(b.id ?? ""), role = Number(b.role);
      if (!/^[0-9a-f-]{36}$/.test(id)) return reply(400, { error: "없는 신청입니다" });
      if (typeof b.role !== "number" || ![0, 1, 2, 3].includes(role)) return reply(400, { error: "역할을 골라 주세요" });
      const want: string[] = Array.isArray(b.sites) ? b.sites.map(String) : [];
      const { data: all, error: e0 } = await db.from("sites").select("id").eq("deleted", false);
      if (e0) throw e0;
      const sites = want.filter((s) => all.some((x) => x.id === s));
      if (role !== 0 && (!sites.length || sites.length !== want.length)) return reply(400, { error: "담당 현장을 다시 골라 주세요" });
      const { data: s, error: e1 } = await db.rpc("signup_take", { i: id });
      if (e1) throw e1;
      if (!s) return reply(404, { error: "이미 처리한 신청입니다" });
      const { data, error } = await db.auth.admin.createUser({ email: `${s.login}@hiba.local`, password_hash: s.hash, email_confirm: true });
      if (error) {
        console.error(error);
        return reply(400, { error: error.code === "email_exists" ? "이미 있는 아이디입니다. 거절한 뒤 다른 아이디로 다시 신청받아 주세요" : "계정을 만들지 못했습니다. 잠시 뒤 다시 해 주세요" });
      }
      const { error: e2 } = await db.from("profiles").insert({ id: data.user.id, login: s.login, name: s.name, role, sites: role === 0 ? null : sites });
      if (e2) {
        console.error(e2);
        await db.auth.admin.deleteUser(data.user.id);
        return reply(500, { error: "계정을 만들지 못했습니다" });
      }
      // 안전 직원만 조직도에 올린다. 여기서 실패해도 계정은 이미 쓸 수 있다
      const { error: e3 } = await db.rpc("signup_done", { i: id, org: role < 2 });
      if (e3) console.error(e3);
      return reply(200, { id: data.user.id, login: s.login });
    }
    const password = String(b.password ?? "");
    if (password.length < 8 || password.length > 72) return reply(400, { error: "비밀번호는 8자 이상으로 정해 주세요" });

    if (b.action === "create") {
      const login = String(b.login ?? "").toLowerCase();
      const role = Number(b.role);
      if (!/^[a-z0-9][a-z0-9._-]{1,30}$/.test(login)) return reply(400, { error: "아이디는 영문 소문자와 숫자로 적어 주세요" });
      if (![0, 1, 2, 3].includes(role)) return reply(400, { error: "역할을 골라 주세요" });
      const { data, error } = await db.auth.admin.createUser({ email: `${login}@hiba.local`, password, email_confirm: true });
      if (error) {
        console.error(error);
        return reply(400, { error: error.code === "email_exists" ? "이미 있는 아이디입니다" : "계정을 만들지 못했습니다. 비밀번호를 더 길게 정해 보세요" });
      }
      // 본사 안전팀은 전체 현장, 나머지는 담당 현장을 고를 때까지 아무 현장도 볼 수 없다
      const { error: e2 } = await db.from("profiles").insert({
        id: data.user.id, login, name: String(b.name ?? "").slice(0, 40), role, sites: role === 0 ? null : [],
      });
      if (e2) {
        console.error(e2);
        await db.auth.admin.deleteUser(data.user.id);
        return reply(500, { error: "계정을 만들지 못했습니다" });
      }
      return reply(200, { id: data.user.id });
    }

    if (b.action === "password") {
      const { data: who } = await db.from("profiles").select("id, login").eq("id", String(b.id)).maybeSingle();
      if (!who) return reply(404, { error: "없는 계정입니다" });
      // 최고 관리자(admin)의 비밀번호는 admin 자신만 바꾼다
      if (who.login === "admin" && who.id !== user.id) return reply(403, { error: "관리자 계정의 비밀번호는 본인만 바꿀 수 있습니다" });
      const { error } = await db.auth.admin.updateUserById(who.id, { password });
      if (error) {
        console.error(error);
        return reply(400, { error: "비밀번호를 바꾸지 못했습니다. 더 길게 정해 보세요" });
      }
      return reply(200, { ok: true });
    }
    return reply(400, { error: "알 수 없는 요청입니다" });
  } catch (e) {
    console.error(e);
    return reply(500, { error: "잠시 뒤 다시 해 주세요" });
  }
});
