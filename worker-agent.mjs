#!/usr/bin/env node
/**
 * DSH Cluster Worker Agent v2（原生 Windows/Linux，仅需 Node 18+，只主动出站）
 * 1) HTTPS 经 CF 长轮询 /agent/poll 注册并领取信令（中心地址/令牌/模型可完全由管理员生成的 BAT 内嵌）。
 * 2) 收到网关 UDP 候选和 nonce 后主动发 HELLO 打洞；网关从真实来源学得本机映射并回 HELLO_ACK。
 * 3) 直连就绪后推理任务优先走 AES-256-GCM 加密 UDP（分片/ACK/重传），结果原路返回；UDP 不可用自动回退 CF 长轮询。
 * 4) 每 2 秒 HELLO 保活、断线立即自动重连，不监听任何入站端口。
 */
import dgram from 'node:dgram';
import crypto from 'node:crypto';
import os from 'node:os';
import fs from 'node:fs';
import path from 'node:path';
import { spawn } from 'node:child_process';
const arg = (name, def = '') => {
  const hit = process.argv.slice(2).find((a) => a.startsWith(`--${name}=`));
  return hit ? hit.slice(name.length + 3) : (process.env[name.toUpperCase().replace(/-/g, '_')] ?? def);
};
const CENTER = arg('center', process.env.CENTER_URL || 'https://ssh.sxdshh.kdns.fr').replace(/\/+$/, '');
const TOKEN = arg('token', process.env.AGENT_TOKEN || '');
const NAME = arg('name', process.env.NODE_NAME || process.env.COMPUTERNAME || 'gpu-node');
const OLLAMA = arg('ollama', process.env.OLLAMA_URL || 'http://127.0.0.1:11434').replace(/\/+$/, '');
// OpenAI-compatible upstream override (Ollama /v1 or Basalt /v1): --openai-base=http://127.0.0.1:8080/v1
const OPENAI_BASE = arg('openai-base', process.env.OPENAI_BASE_URL || '').replace(/\/+$/, '');
const FORCE_MODELS = arg('models', process.env.MODELS || '').split(',').map((s) => s.trim()).filter(Boolean);
const IMAGE_MODEL = arg('image-model', process.env.IMAGE_MODEL || '');
const IMAGE_DIR = arg('image-dir', process.env.IMAGE_DIR || 'C:\\dsh-cluster');
const IMAGE_SERVER = arg('image-server', process.env.IMAGE_SERVER_URL || 'http://127.0.0.1:17860').replace(/\/+$/, '');
let imageServerChild = null;
if (!TOKEN) { console.error('missing agent token'); process.exit(2); }
const auth = { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json' };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const INSTANCE = crypto.randomBytes(6).toString('hex');
const log = (...a) => console.log(new Date().toISOString(), ...a);
let models = IMAGE_MODEL ? [IMAGE_MODEL] : FORCE_MODELS.slice();
let stopping = false;
process.on('SIGINT', () => { stopping = true; process.exit(0); });
process.on('SIGTERM', () => { stopping = true; process.exit(0); });
const hmac = (key, s) => crypto.createHmac('sha256', key).update(s).digest('hex');

async function syncModels() {
  if (IMAGE_MODEL) return true;
  if (FORCE_MODELS.length) return true;
  try {
    const r = await fetch(`${OLLAMA}/v1/models`, { signal: AbortSignal.timeout(4000) });
    if (!r.ok) throw new Error(`Ollama HTTP ${r.status}`);
    const j = await r.json();
    models = [...new Set((j.data || []).map((m) => m.id).filter(Boolean))];
    return true;
  } catch (e) { log('sync Ollama models failed:', e.message); models = []; return false; }
}
const IMG_SIGMAS = '1.0,0.978453,0.95418,0.926626,0.89508,0.845148,0.704534,0.414568,0.0';
async function imageServerReady(timeoutMs = 1500) {
  try { const r = await fetch(`${IMAGE_SERVER}/sdapi/v1/options`, { signal: AbortSignal.timeout(timeoutMs) }); return r.ok; } catch { return false; }
}
async function ensureImageServer() {
  if (!IMAGE_MODEL || await imageServerReady()) return true;
  const inRoot = path.join(IMAGE_DIR, 'bin', 'sd-server.exe');
  const nestedBin = path.join(IMAGE_DIR, 'models', IMAGE_MODEL, '..', '..', 'bin', 'sd-server.exe');
  const bin = fs.existsSync(inRoot) ? inRoot : nestedBin;
  if (!fs.existsSync(bin)) { log('warm image server unavailable (sd-server.exe missing)'); return false; }
  const nested = path.join(IMAGE_DIR, 'models', IMAGE_MODEL);
  const root = fs.existsSync(path.join(nested, 'dit-q4.gguf')) ? nested : IMAGE_DIR;
  const u = new URL(IMAGE_SERVER); const port = String(u.port || (u.protocol === 'https:' ? 443 : 80));
  const maxVram = arg('image-max-vram', process.env.IMAGE_MAX_VRAM || '10');
  // 不卸载到 CPU：让 DiT/VAE 权重常驻专用显存；RTX3060 12G 留约 2G 给系统，4060 8G 由本机服务用 max-vram 7。
  const args = ['--diffusion-model', path.join(root, 'dit-q4.gguf'), '--llm', path.join(root, 'encoder-q4.gguf'), '--vae', path.join(root, 'vae.safetensors'),
    '--listen-ip', '127.0.0.1', '--listen-port', port, '--eager-load', '--max-vram', maxVram, '--weight-residency-ttl', '-1', '--attn-type', 'diffusion=flash', '-t', '32'];
  log('starting persistent sd-server + eager-load ...');
  imageServerChild = spawn(bin, args, { cwd: path.dirname(bin), windowsHide: true, stdio: 'ignore' });
  imageServerChild.on('exit', (code) => { log('sd-server exited', code); imageServerChild = null; });
  const deadline = Date.now() + 60000;
  while (Date.now() < deadline) { if (await imageServerReady(1000)) break; await sleep(300); }
  if (!await imageServerReady(3000)) { log('sd-server not ready in time'); return false; }
  const t0 = Date.now();
  try {
    const r = await fetch(`${IMAGE_SERVER}/sdapi/v1/txt2img`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ prompt: 'warmup', steps: 8, cfg_scale: 1, width: 256, height: 256, sampler_name: 'Euler', seed: 1, n_iter: 1, batch_size: 1 }), signal: AbortSignal.timeout(300000) });
    if (!r.ok) throw new Error(`HTTP ${r.status}`);
    await r.json(); log(`sd-server warmup completed in ${((Date.now() - t0) / 1000).toFixed(2)}s`);
  } catch (e) { log('sd-server warmup failed:', e.message); }
  return true;
}
async function runImageJob(job) {
  try {
    // 生图前先做健康检查：sd-server 掉线/挂起就（重新）拉起，避免直接 fetch 卡满超时
    try { await ensureImageServer(); } catch (e) { log('ensureImageServer failed:', e.message); }
    const req = JSON.parse(Buffer.from(job.body || '', 'base64').toString('utf8') || '{}');
    const [w, h] = String(req.size || '1024x1024').toLowerCase().split('x').map((n) => Math.max(256, Math.min(1536, parseInt(n, 10) || 1024)));
    const width = w, height = h;
    try {
      const payload = { prompt: String(req.prompt || ''), negative_prompt: String(req.negative_prompt || ''), steps: Number(req.steps || 8), cfg_scale: 1.0, width, height, sampler_name: 'Euler', seed: Number.isFinite(Number(req.seed)) && Number(req.seed) >= 0 ? Number(req.seed) : -1, n_iter: 1, batch_size: 1 };
      const r = await fetch(`${IMAGE_SERVER}/sdapi/v1/txt2img`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(payload), signal: AbortSignal.timeout(Math.max(30000, Math.min(120000, Number(req.timeoutMs) || 120000))) });
      if (!r.ok) throw new Error(`sd-server HTTP ${r.status}`);
      const out = await r.json(); const b64 = Array.isArray(out.images) ? out.images[0] : '';
      if (!b64) throw new Error('sd-server returned no image');
      return { id: job.id, status: 200, headers: { 'content-type': 'application/json' }, bodyBase64: Buffer.from(JSON.stringify({ __dshRemoteImage: true, base64: b64, width, height })).toString('base64') };
    } catch (warmErr) { log(`warm sd-server failed (${warmErr.message}); fallback to sd-cli`); }
    const bin = path.join(IMAGE_DIR, 'bin', 'sd-cli.exe');
    const nested = path.join(IMAGE_DIR, 'models', IMAGE_MODEL);
    const root = fs.existsSync(path.join(nested, 'dit-q4.gguf')) ? nested : IMAGE_DIR;
    const out = path.join(os.tmpdir(), `dsh-remote-img-${crypto.randomBytes(6).toString('hex')}.png`);
    const args = ['--diffusion-model', path.join(root, 'dit-q4.gguf'), '--llm', path.join(root, 'encoder-q4.gguf'), '--vae', path.join(root, 'vae.safetensors'),
      '-p', String(req.prompt || ''), '--steps', String(req.steps || 8), '--cfg-scale', '1.0', '--sampling-method', 'euler', '--sigmas', IMG_SIGMAS,
      '-W', String(width), '-H', String(height), '--attn-type', 'diffusion=flash', '--offload-to-cpu', '-o', out];
    if (req.negative_prompt) args.push('-n', String(req.negative_prompt));
    if (Number.isFinite(Number(req.seed)) && Number(req.seed) >= 0) args.push('--seed', String(req.seed));
    await new Promise((resolve, reject) => {
      const child = spawn(bin, args, { cwd: path.join(IMAGE_DIR, 'bin'), windowsHide: true });
      let tail = ''; const keep = (c) => { tail = (tail + c.toString()).slice(-1200); };
      child.stdout.on('data', keep); child.stderr.on('data', keep);
      const timer = setTimeout(() => { try { child.kill(); } catch {} reject(new Error('sd-cli timeout')); }, Math.max(30000, Math.min(180000, Number(req.timeoutMs) || 180000)));
      child.on('error', (e) => { clearTimeout(timer); reject(e); });
      child.on('close', (code) => { clearTimeout(timer); if (code === 0) resolve(); else reject(new Error(`sd-cli exit ${code} ${tail.slice(-240)}`)); });
    });
    const png = fs.readFileSync(out); try { fs.unlinkSync(out); } catch {}
    return { id: job.id, status: 200, headers: { 'content-type': 'application/json' }, bodyBase64: Buffer.from(JSON.stringify({ __dshRemoteImage: true, base64: png.toString('base64'), width, height })).toString('base64') };
  } catch (e) { return { id: job.id, error: String(e.message || e).slice(0, 500) }; }
}
/** 真流式：单连接 NDJSON 请求体边读边送中心（一次公网连接，无每 token POST 开销） */
async function postStreamChunk(msg) {
  try {
    await fetch(`${CENTER}/agent/stream`, { method: 'POST', headers: auth, body: JSON.stringify(msg), signal: AbortSignal.timeout(30000) });
  } catch (e) { log('agent-stream failed:', e.message); }
}
async function streamUpstream(job, url, init) {
  const r = await fetch(url, init);
  const ct = r.headers.get('content-type') || 'application/json; charset=utf-8';
  if (!job.stream || !r.ok || !r.body || !ct.includes('text/event-stream')) {
    const buf = Buffer.from(await r.arrayBuffer());
    return { id: job.id, status: r.status, headers: { 'content-type': ct }, bodyBase64: buf.toString('base64') };
  }
  const hd = { 'content-type': ct };
  const line = (obj) => Buffer.from(JSON.stringify(obj) + '\n');
  const saved = [];
  const rs = new ReadableStream({
    async start(controller) {
      try {
        controller.enqueue(line({ id: job.id, status: r.status, headers: hd }));
        const reader = r.body.getReader();
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          const b = Buffer.from(value);
          saved.push(b);
          controller.enqueue(line({ id: job.id, chunk: b.toString('base64') }));
        }
        controller.enqueue(line({ id: job.id, done: true, status: r.status }));
        controller.close();
      } catch (e) {
        log('stream read error:', e.message);
        try { controller.close(); } catch {}
      }
    }
  });
  try {
    const up = await fetch(`${CENTER}/agent/stream`, {
      method: 'POST', headers: { ...auth, 'content-type': 'application/x-ndjson' },
      body: rs, duplex: 'half', signal: AbortSignal.timeout(600000),
    });
    if (!up.ok) throw new Error('stream feed HTTP ' + up.status);
    return { id: job.id, status: r.status, headers: hd, bodyBase64: '' };
  } catch (e) {
    log('stream feed failed, fallback batched:', e.message);
    for (let i = 0; i < saved.length; i += 16) {
      const merged = Buffer.concat(saved.slice(i, i + 16)).toString('base64');
      await postStreamChunk({ id: job.id, chunk: merged });
    }
    await postStreamChunk({ id: job.id, done: true, status: r.status });
    return { id: job.id, status: r.status, headers: hd, bodyBase64: '' };
  }
}
async function runJob(job) {
  if (IMAGE_MODEL && (job.model === IMAGE_MODEL || String(job.path || '').includes('images/'))) return runImageJob(job);
  const headers = { 'content-type': (job.headers && job.headers['content-type']) || 'application/json' };
  const init = { method: job.method || 'POST', headers };
  if (job.body) init.body = Buffer.from(job.body, 'base64');
  try {
    const upBase = OPENAI_BASE || `${OLLAMA}/v1`;
    return await streamUpstream(job, `${upBase}/${String(job.path || '').replace(/^\/+/, '')}`, init);
  } catch (e) { return { id: job.id, error: String(e.message || e) }; }
}
// ================= UDP direct data plane =================
let signalNonce = '', udpKey = null, candidates = [], udpReady = false, lastAckAt = 0;
const reassembly = new Map(); const pendingOut = new Map();
const sock = dgram.createSocket('udp4');
function sendControl(t) {
  if (!udpKey || !signalNonce || !candidates.length) return;
  const j = JSON.stringify({ t, n: signalNonce, name: NAME, instance: INSTANCE, h: hmac(udpKey, t === 'hello' ? `hello:${signalNonce}:${INSTANCE}` : `${t}:${signalNonce}`) });
  const b = Buffer.concat([Buffer.from([1]), Buffer.from(j)]);
  for (const c of candidates) sock.send(b, c.port, c.address, () => {});
}
function sendHello() { sendControl('hello'); }
function sendFragments(blob, fixedId) {
  const CHUNK = 4000; const id = fixedId || crypto.randomInt(1, 0xffffffff), total = Math.ceil(blob.length / CHUNK);
  return new Promise((resolve) => {
    let attempts = 0, done = false, timer = null; const addr = { address: lastGwAddr.address, port: lastGwAddr.port };
    const send = () => {
      if (done) return; attempts++;
      for (let i = 0; i < total; i++) {
        const h = Buffer.alloc(9); h[0] = 2; h.writeUInt32BE(id, 1); h.writeUInt16BE(total, 5); h.writeUInt16BE(i, 7);
        sock.send(Buffer.concat([h, blob.subarray(i * CHUNK, (i + 1) * CHUNK)]), addr.port, addr.address, () => {});
      }
      if (attempts >= 5) { done = true; pendingOut.delete(id); resolve(false); return; }
      timer = setTimeout(send, 350);
    };
    pendingOut.set(id, () => { if (!done) { done = true; clearTimeout(timer); resolve(true); } });
    send();
  });
}
function encrypt(obj) {
  const iv = crypto.randomBytes(12), c = crypto.createCipheriv('aes-256-gcm', udpKey, iv);
  const enc = Buffer.concat([c.update(Buffer.from(JSON.stringify(obj), 'utf8')), c.final()]);
  return Buffer.concat([iv, enc, c.getAuthTag()]);
}
function decrypt(blob) {
  const d = crypto.createDecipheriv('aes-256-gcm', udpKey, blob.subarray(0, 12)); d.setAuthTag(blob.subarray(blob.length - 16));
  return JSON.parse(Buffer.concat([d.update(blob.subarray(12, blob.length - 16)), d.final()]).toString('utf8'));
}
let lastGwAddr = null;
sock.on('message', async (msg, rinfo) => {
  if (!udpKey || !msg.length) return;
  const type = msg[0];
  if (type === 1) {
    let j; try { j = JSON.parse(msg.subarray(1).toString('utf8')); } catch { return; }
    if (j.t === 'hello-ack' && j.n === signalNonce && j.h === hmac(udpKey, `hello-ack:${signalNonce}`)) { udpReady = true; lastAckAt = Date.now(); return; }
    return;
  }
  if (type === 3 && msg.length >= 5) { const cb = pendingOut.get(msg.readUInt32BE(1)); if (cb) cb(); return; }
  if (type === 2 && msg.length >= 10) {
    const id = msg.readUInt32BE(1), total = msg.readUInt16BE(5), idx = msg.readUInt16BE(7); const frag = msg.subarray(9);
    let r = reassembly.get(id); if (!r) { r = { total, parts: new Array(total), got: 0 }; reassembly.set(id, r); }
    if (r.total !== total) return;
    if (!r.parts[idx]) { r.parts[idx] = frag; r.got++; }
    if (r.got !== r.total) return;
    reassembly.delete(id);
    const ack = Buffer.alloc(5); ack[0] = 3; ack.writeUInt32BE(id, 1); sock.send(ack, rinfo.port, rinfo.address, () => {});
    try {
      const env = decrypt(Buffer.concat(r.parts)); const job = env.payload || env; lastGwAddr = rinfo; udpReady = true; lastAckAt = Date.now();
      log(`UDP job ${job.id} ${job.method} /v1/${job.path}`);
      const result = await runJob(job);
      await sendFragments(encrypt(result), env.__udpId);
    } catch (e) { log('UDP job failed:', e.message); }
  }
});
sock.bind(0, '0.0.0.0', () => { try { sock.setRecvBufferSize(8 * 1024 * 1024); sock.setSendBufferSize(8 * 1024 * 1024); } catch {} log('agent udp socket', sock.address().port); });
sock.on('error', (e) => log('agent udp error:', e.message));
setInterval(() => sendHello(), 2000).unref?.();
function updateSignal(sig) {
  if (!sig || !sig.nonce || !Array.isArray(sig.candidates)) return;
  if (sig.nonce !== signalNonce) { signalNonce = sig.nonce; udpKey = crypto.createHash('sha256').update(`${TOKEN}:${signalNonce}`).digest(); udpReady = false; }
  candidates = sig.candidates.filter((c) => c && c.address && c.port);
  sendHello();
}

async function loop() {
  let backoff = 1000;
  log(`agent ${NAME} -> ${CENTER} ollama=${OLLAMA} (UDP direct enabled)`);
  while (!stopping) {
    try {
      await syncModels();
      const r = await fetch(`${CENTER}/agent/poll`, { method: 'POST', headers: auth, body: JSON.stringify({ name: NAME, models }), signal: AbortSignal.timeout(35000) });
      if (r.status === 401) throw new Error('agent token rejected');
      if (!r.ok) throw new Error(`poll HTTP ${r.status}`);
      backoff = 1000;
      const data = await r.json();
      if (data.signal) updateSignal(data.signal);
      const job = data.job; if (!job) continue;
      log(`CF job ${job.id} ${job.method} /v1/${job.path}`);
      const result = await runJob(job);
      await fetch(`${CENTER}/agent/result`, { method: 'POST', headers: auth, body: JSON.stringify(result), signal: AbortSignal.timeout(30000) });
    } catch (e) {
      log('agent error:', e.message, `retry ${backoff}ms`); await sleep(backoff); backoff = Math.min(15000, backoff * 2);
    }
  }
}
if (IMAGE_MODEL) await ensureImageServer();
loop();
