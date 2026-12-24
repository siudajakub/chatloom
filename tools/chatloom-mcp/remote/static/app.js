"use strict";
const $ = (id) => document.getElementById(id);
const data = JSON.parse($("data").textContent);
if (data.enrol) { // the secret stays in the fragment, so it never reaches a server log
  data.link = location.hash.slice(1);
  history.replaceState(null, "", location.pathname);
}
const say = (text, kind) => { const s = $("status"); s.textContent = text; s.className = kind || "muted"; };
const b64 = (buf) => btoa(String.fromCharCode(...new Uint8Array(buf))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const raw = (s) => Uint8Array.from(atob(s.replace(/-/g, "+").replace(/_/g, "/")), (c) => c.charCodeAt(0));

async function post(path, body) {
  const res = await fetch(path, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body), credentials: "same-origin" });
  let out = {};
  try { out = await res.json(); } catch (_) { /* handled below */ }
  if (!res.ok) throw new Error(out.error || "Something went wrong. Try again.");
  return out;
}

async function sign(purpose, extra) {
  const c = await post("/api/challenge", { purpose, ...extra });
  const cred = await navigator.credentials.get({ publicKey: {
    challenge: raw(c.challenge), rpId: c.rpId, userVerification: "required", timeout: 120000,
    allowCredentials: c.allow.map((id) => ({ type: "public-key", id: raw(id) })) } });
  return { id: b64(cred.rawId), clientDataJSON: b64(cred.response.clientDataJSON),
    authenticatorData: b64(cred.response.authenticatorData), signature: b64(cred.response.signature) };
}

function busy(on) { document.querySelectorAll("button").forEach((b) => { b.disabled = on; }); }

async function run(fn) {
  busy(true);
  say("");
  try { await fn(); } catch (e) {
    say(e.name === "NotAllowedError" ? "The passkey was not used. Try again." : e.message, "danger");
    busy(false);
  }
}
const on = (id, fn) => { const el = $(id); if (el) el.addEventListener("click", () => run(fn)); };

on("login", async () => { await post("/api/login", { assertion: await sign("login", {}) }); location.reload(); });

on("enrol", async () => {
  const c = await post("/api/enrol/options", { link: data.link });
  const cred = await navigator.credentials.create({ publicKey: {
    challenge: raw(c.challenge), rp: { id: c.rpId, name: "ChatLoom" },
    user: { id: raw(c.userId), name: "ChatLoom owner", displayName: "ChatLoom owner" },
    pubKeyCredParams: [{ type: "public-key", alg: -7 }], timeout: 120000, attestation: "none",
    excludeCredentials: c.exclude.map((id) => ({ type: "public-key", id: raw(id) })),
    authenticatorSelection: { residentKey: "required", requireResidentKey: true, userVerification: "required" } } });
  await post("/api/enrol", { link: data.link, label: navigator.platform || "Passkey", credential: {
    id: b64(cred.rawId), clientDataJSON: b64(cred.response.clientDataJSON),
    authenticatorData: b64(cred.response.getAuthenticatorData()) } });
  $("enrol").hidden = true;
  say("Passkey added. You can close this page.", "ok");
});

const checked = (name) => [...document.querySelectorAll(`input[name=${name}]:checked`)].map((i) => i.value);
on("allow", async () => {
  const choice = { request: data.request, scopes: checked("scope"), networks: checked("network"), days: Number($("days").value) };
  if (!choice.networks.length) throw new Error("Choose at least one network.");
  location.replace((await post("/api/consent", { ...choice, decision: "allow", assertion: await sign("consent", choice) })).redirect);
});
on("deny", async () => { location.replace((await post("/api/consent", { request: data.request, decision: "deny" })).redirect); });
on("all", async () => { document.querySelectorAll("input[name=network]").forEach((i) => { i.checked = true; }); busy(false); });

const WORDS = { sent: ["Sent.", "ok"], failed: ["Not sent. The network refused it.", "danger"],
  unknown: ["We can't tell whether it was sent. Check the chat before you try again.", "warn"] };
on("approve", async () => {
  const out = await post("/api/approve", { approval: data.approval, digest: data.digest, assertion: await sign("approve", { approval: data.approval, digest: data.digest }) });
  document.querySelector(".actions").hidden = true;
  say(...(WORDS[out.state] || ["Done.", "muted"]));
});
on("reject", async () => {
  await post("/api/reject", { approval: data.approval });
  document.querySelector(".actions").hidden = true;
  say("Rejected. Nothing was sent.");
});
document.querySelectorAll("button[data-revoke]").forEach((b) => b.addEventListener("click", () => run(async () => {
  await post("/api/revoke", { grant: b.dataset.revoke }); location.reload(); })));
on("connect", async () => { await post("/api/connect", {}); location.reload(); });
on("logout", async () => { await post("/api/logout", {}); location.reload(); });
