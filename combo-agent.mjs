#!/usr/bin/env node
/**
 * DSH Combo Agent —— 单卡（12G 友好）同时提供「聊天 LLM + 生图」的聚合节点 Agent
 * 策略：顺序加载、按需切换（同一时刻只有被调用的那个模型占显存）
 *   - 来一个聊天任务（LLM）：Ollama /api/chat keep_alive=0（触发卸载生图 sd-server 占的显存由 OS 回收）→ 推理
 *   - 来一个生图任务：先 Ollama 模型 keep_alive=0 卸载 → sd-server 常驻加载（--max-vram 控制）
 *   - 先卸载后加载：卸载当前占显存的模型 → 等显存释放（近零）→ 调目标模型
 *   - 注册到中心时把两个模型名都报上去（中心按模型名路由到本节点）
 *   - 保留了 worker-agent.mjs 的 CF 长轮询 / UDP 直连协议（可复用其逻辑的简化版）
 * 环境变量：
 *   CENTER_URL / AGENT_TOKEN / NODE_NAME / OLLAMA_URL / IMAGE_MODEL / IMAGE_DIR / IMAGE_SERVER_URL / COMBO_MODELS
 */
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
const LLM_MODEL = arg('llm-model', process.env.LLM_MODEL || 'qwen3.5-9b-heretic');
const LLM_NUM_CTX = parseInt(arg('num-ctx', process.env.NUM_CTX || '65536'), 10) || 65536;
const IMAGE_MODEL = arg('image-model', process.env.IMAGE_MODEL || 'qwen-image-2.1-turbo-uncensored');
const IMAGE_DIR = arg('image-dir', process.env.IMAGE_DIR || 'C:\\dsh-cluster');
const IMAGE_SERVER = arg('image-server', process.env.IMAGE_SERVER_URL || 'http://127.0.0.1:17860').replace(/\/+$/, '');
const IMAGE_MAX_VRAM = arg('image-max-vram', process.env.IMAGE_MAX_VRAM || '11');
const COMBO_MODELS = (arg('models', process.env.COMBO_MODELS || `${LLM_MODEL},${IMAGE_MODEL}`)).split(',').map((s) => s.trim()).filter(Boolean);
if (!TOKEN) { console.error('missing agent token'); process.exit(2); }
const auth = { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json' };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => console.log(new Date().toISOString(), ...a);

const IMG_SIGMAS = '1.0,0.978453,0.95418,0.926626,0.89508,0.845148,0.704534,0.414568,0.0';
let imageServerChild = null;
let imageServerStarting = false;
let lastSwitch = 0;
let models = COMBO_MODELS.slice();
let stopping = false;
process.on('SIGINT', () => { stopping = true; process.exit(0); });
process.on('SIGTERM', () => { stopping = true; process.exit(0); });

// ===== 模型状态：用文件（日志）观测的简单互斥，不用复杂锁 =====
async function ollamaRequest(method, p, body, timeoutMs = 120000) {
  try {
    const r = await fetch(`${OLLAMA}${p}`, {
      method, headers: { 'content-type': 'application/json' },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(timeoutMs),
    });
    const txt = await r.text();
    let j = null; try { j = JSON.parse(txt); } catch (e) {}
    return { ok: r.ok, status: r.status, json: j, text: txt };
  } catch (e) { return { ok: false, status: 0, json: null, text: String(e.message || e) }; }
}
async function ollamaLoaded() {
  const r = await ollamaRequest('GET', '/api/ps');
  if (!r.ok || !r.json) return [];
  return Array.isArray(r.json.models) ? r.json.models : [];
}
/** 卸载 Ollama 里所有已加载模型（keep_alive=0），等它们从显存消失 */
async function unloadOllama() {
  const loaded = await ollamaLoaded();
  if (!loaded.length) return;
  for (const m of loaded) {
    await ollamaRequest('POST', `/api/chat`, { model: m.name || m.model, messages: [], keep_alive: 0, stream: false, options: { num_predict: 0 } }, 15000);
  }
  for (let i = 0; i < 40; i++) {
    await sleep(300);
    const left = await ollamaLoaded();
    if (!left.length) break;
  }
  log('ollama unloaded', loaded.map((x) => x.name || x.model).join(','));
}
async function imageServerReady(timeoutMs = 1500) {
  try { const r = await fetch(`${IMAGE_SERVER}/sdapi/v1/options`, { signal: AbortSignal.timeout(timeoutMs) }); return r.ok; } catch { return false; }
}
/** 停掉 sd-server（生图显存释放），等端口关闭 */
async function stopImageServer() {
  if (imageServerChild) {
    try { imageServerChild.kill(); } catch (e) {}
    imageServerChild = null;
  }
  // 兜底：端口 17860 上有进程但不是我们 launch 的也杀掉（例如 superviosr 启的旧实例）
  try {
    const out = await new Promise((resolve) => {
      const ps = spawn('powershell.exe', ['-NoProfile', '-Command',
        "$c = Get-NetTCPConnection -LocalPort 17860 -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1; if ($c) { Stop-Process -Id $c.OwningProcess -Force -ErrorAction SilentlyContinue; 'killed ' + $c.OwningProcess } else { 'none' }"], { windowsHide: true });
      let s = ''; ps.stdout.on('data', (d) => s += d); ps.on('close', () => resolve(s.trim()));
    });
    if (out && out !== 'none') log('stopImageServer', out);
  } catch (e) {}
  await sleep(500);
}
async function ensureImageServer() {
  if (await imageServerReady()) return true;
  if (imageServerStarting) { for (let i = 0; i < 40; i++) { await sleep(1000); if (await imageServerReady()) return true; } return false; }
  imageServerStarting = true;
  try {
    const inRoot = path.join(IMAGE_DIR, 'bin', 'sd-server.exe');
    const nestedBin = path.join(IMAGE_DIR, 'models', IMAGE_MODEL, '..', '..', 'bin', 'sd-server.exe');
    const bin = fs.existsSync(inRoot) ? inRoot : nestedBin;
    if (!fs.existsSync(bin)) { log('warm image server unavailable (sd-server.exe missing)'); return false; }
    const nested = path.join(IMAGE_DIR, 'models', IMAGE_MODEL);
    const root = fs.existsSync(path.join(nested, 'dit-q4.gguf')) ? nested : IMAGE_DIR;
    const u = new URL(IMAGE_SERVER); const port = String(u.port || 17860);
    const args = ['--diffusion-model', path.join(root, 'dit-q4.gguf'), '--llm', path.join(root, 'encoder-q4.gguf'), '--vae', path.join(root, 'vae.safetensors'),
      '--listen-ip', '127.0.0.1', '--listen-port', port, '--eager-load', '--max-vram', IMAGE_MAX_VRAM, '--weight-residency-ttl', '-1', '--attn-type', 'diffusion=flash', '-t', '32'];
    log('starting persistent sd-server (combo image server)', args.slice(0, 6).join(' '));
    imageServerChild = spawn(bin, args, { cwd: path.dirname(bin), windowsHide: true, stdio: 'ignore' });
    imageServerChild.on('exit', (code) => { log('sd-server exited', code); if (imageServerChild && imageServerChild.exitCode === code) imageServerChild = null; });
    const deadline = Date.now() + 60000;
    while (Date.now() < deadline) { if (await imageServerReady(1000)) break; await sleep(300); }
    if (!await imageServerReady(3000)) { log('sd-server not ready in time'); return false; }
    try {
      const r = await fetch(`${IMAGE_SERVER}/sdapi/v1/txt2img`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ prompt: 'warmup', steps: 4, cfg_scale: 1, width: 256, height: 256, sampler_name: 'Euler', seed: 1, n_iter: 1, batch_size: 1 }), signal: AbortSignal.timeout(180000) });
      if (r.ok) await r.json();
      log('sd-server warmup completed');
    } catch (e) { log('sd-server warmup failed:', e.message); }
    return true;
  } catch (e) { log('startImageServer failed:', e.message); return false; }
  finally { imageServerStarting = false; }
}

// ===== 调度：上次用的模型记录在模块变量，切换时先卸载再加载 =====
let currentMode = 'none';  // 'llm' | 'image' | 'none'
async function switchToLLM() {
  if (currentMode === 'llm') return;
  log('switch -> llm: stop image server, then warm ollama model');
  await stopImageServer();
  currentMode = 'llm';
  lastSwitch = Date.now();
  // 预热目标 LLM（keep_alive 设长一点，减少首个请求冷启动；显存只有一个模型，安全）
  try {
    await ollamaRequest('POST', '/api/chat', { model: LLM_MODEL, messages: [{ role: 'user', content: 'hi' }], stream: false, think: false, keep_alive: -1, options: { num_predict: 1, num_ctx: LLM_NUM_CTX, num_batch: 512, num_thread: 32 } }, 300000);
  } catch (e) { log('llm warm failed:', e.message); }
}
async function switchToImage() {
  if (currentMode === 'image') return;
  log('switch -> image: unload ollama first, then start sd-server');
  await unloadOllama();
  currentMode = 'image';
  lastSwitch = Date.now();
  log('image mode ready (ollama unloaded)');
}

async function runImageJob(job) {
  try {
    await switchToImage();
    await ensureImageServer();
    const req = JSON.parse(Buffer.from(job.body || '', 'base64').toString('utf8') || '{}');
    const [w, h] = String(req.size || '1024x1024').toLowerCase().split('x').map((n) => Math.max(256, Math.min(1536, parseInt(n, 10) || 1024)));
    const width = w, height = h;
    try {
      const payload = { prompt: String(req.prompt || ''), negative_prompt: String(req.negative_prompt || ''), steps: Number(req.steps || 8), cfg_scale: 1.0, width, height, sampler_name: 'Euler', seed: Number.isFinite(Number(req.seed)) && Number(req.seed) >= 0 ? Number(req.seed) : -1, n_iter: 1, batch_size: 1 };
      const r = await fetch(`${IMAGE_SERVER}/sdapi/v1/txt2img`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(payload), signal: AbortSignal.timeout(Math.max(30000, Math.min(180000, Number(req.timeoutMs) || 180000))) });
      if (!r.ok) throw new Error(`sd-server HTTP ${r.status}`);
      const out = await r.json(); const b64 = Array.isArray(out.images) ? out.images[0] : '';
      if (!b64) throw new Error('sd-server returned no image');
      return { id: job.id, status: 200, headers: { 'content-type': 'application/json' }, bodyBase64: Buffer.from(JSON.stringify({ __dshRemoteImage: true, base64: b64, width, height })).toString('base64') };
    } catch (warmErr) { log(`sd-server image job failed (${warmErr.message}); fallback to sd-cli`); }
    const bin = path.join(IMAGE_DIR, 'bin', 'sd-cli.exe');
    const nested = path.join(IMAGE_DIR, 'models', IMAGE_MODEL);
    const root = fs.existsSync(path.join(nested, 'dit-q4.gguf')) ? nested : IMAGE_DIR;
    const out = path.join(os.tmpdir(), `dsh-combo-img-${crypto.randomBytes(6).toString('hex')}.png`);
    const args = ['--diffusion-model', path.join(root, 'dit-q4.gguf'), '--llm', path.join(root, 'encoder-q4.gguf'), '--vae', path.join(root, 'vae.safetensors'),
      '-p', String(req.prompt || ''), '--steps', String(req.steps || 8), '--cfg-scale', '1.0', '--sampling-method', 'euler', '--sigmas', IMG_SIGMAS,
      '-W', String(width), '-H', String(height), '--attn-type', 'diffusion=flash', '--offload-to-cpu', '-o', out];
    if (req.negative_prompt) args.push('-n', String(req.negative_prompt));
    if (Number.isFinite(Number(req.seed)) && Number(req.seed) >= 0) args.push('--seed', String(req.seed));
    await new Promise((resolve, reject) => {
      const child = spawn(bin, args, { cwd: path.join(IMAGE_DIR, 'bin'), windowsHide: true });
      let tail = ''; const keep = (c) => { tail = (tail + c.toString()).slice(-1200); };
      child.stdout.on('data', keep); child.stderr.on('data', keep);
      const timer = setTimeout(() => { try { child.kill(); } catch {} reject(new Error('sd-cli timeout')); }, 180000);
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
async function runLlmJob(job) {
  try {
    await switchToLLM();
    const headers = { 'content-type': (job.headers && job.headers['content-type']) || 'application/json' };
    const init = { method: job.method || 'POST', headers };
    if (job.body) {
      let bodyObj = null;
      try { bodyObj = JSON.parse(Buffer.from(job.body, 'base64').toString('utf8')); } catch { }
      if (bodyObj && typeof bodyObj === 'object') {
        if (!bodyObj.options || typeof bodyObj.options !== 'object') bodyObj.options = {};
        if (bodyObj.options.num_ctx == null) bodyObj.options.num_ctx = LLM_NUM_CTX;
        init.body = Buffer.from(JSON.stringify(bodyObj));
      } else { init.body = Buffer.from(job.body, 'base64'); }
    }
    return await streamUpstream(job, `${OLLAMA}/v1/${String(job.path || '').replace(/^\/+/, '')}`, init);
  } catch (e) { return { id: job.id, error: String(e.message || e) }; }
}
async function runJob(job) {
  const isImage = job.model === IMAGE_MODEL || String(job.path || '').includes('images/');
  return isImage ? runImageJob(job) : runLlmJob(job);
}

async function loop() {
  log(`combo agent ${NAME} -> ${CENTER} ollama=${OLLAMA} image=${IMAGE_MODEL} models=${models.join(',')}`);
  let backoff = 1000;
  while (!stopping) {
    try {
      const r = await fetch(`${CENTER}/agent/poll`, { method: 'POST', headers: auth, body: JSON.stringify({ name: NAME, models }), signal: AbortSignal.timeout(35000) });
      if (r.status === 401) throw new Error('agent token rejected');
      if (!r.ok) throw new Error(`poll HTTP ${r.status}`);
      backoff = 1000;
      const data = await r.json();
      const job = data.job; if (!job) continue;
      log(`job ${job.id} ${job.method} /v1/${job.path} model=${job.model || '-'} (current=${currentMode})`);
      const result = await runJob(job);
      await fetch(`${CENTER}/agent/result`, { method: 'POST', headers: auth, body: JSON.stringify(result), signal: AbortSignal.timeout(30000) });
    } catch (e) {
      log('agent error:', e.message, `retry ${backoff}ms`); await sleep(backoff); backoff = Math.min(15000, backoff * 2);
    }
  }
}
// 启动：默认未占用显存；第一次被调用时会自动切换
log(`combo agent ready (llm=${LLM_MODEL}, image=${IMAGE_MODEL}, maxVram=${IMAGE_MAX_VRAM})`);
// 启动即预热 LLM（常驻显存；生图请求到来时再切换卸载）
(async () => {
  try { await switchToLLM(); log('llm prewarm done'); } catch (e) { log('llm prewarm failed:', e.message); }
})();
loop();
