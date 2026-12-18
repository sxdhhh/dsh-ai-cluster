#!/usr/bin/env node
/**
 * DSH Cluster Worker Agent（Windows/Linux 通用，仅需 Node 18+，只出站）
 * 主动长轮询中心网关：POST {CENTER_URL}/agent/poll，领取推理任务后访问本机 Ollama，
 * 再 POST /agent/result 回传。中心网关无需、也无法主动连接本机；不需要公网 IP/Tailscale。
 * 环境变量或参数：
 *   CENTER_URL=https://ssh.sxdshh.kdns.fr   中心网关（不含 /v1）
 *   AGENT_TOKEN=<网关 cluster.agentToken>
 *   NODE_NAME=gpu-3060-01
 *   OLLAMA_URL=http://127.0.0.1:11434
 *   MODELS=model1,model2（可选，强制声明；默认每次向 Ollama /v1/models 同步）
 */
const arg = (name, def = '') => {
  const hit = process.argv.slice(2).find((a) => a.startsWith(`--${name}=`));
  return hit ? hit.slice(name.length + 3) : (process.env[name.toUpperCase().replace(/-/g, '_')] ?? def);
};
const CENTER = arg('center', process.env.CENTER_URL || 'https://ssh.sxdshh.kdns.fr').replace(/\/+$/, '');
const TOKEN = arg('token', process.env.AGENT_TOKEN || '');
const NAME = arg('name', process.env.NODE_NAME || process.env.COMPUTERNAME || 'gpu-node');
const OLLAMA = arg('ollama', process.env.OLLAMA_URL || 'http://127.0.0.1:11434').replace(/\/+$/, '');
const FORCE_MODELS = arg('models', process.env.MODELS || '').split(',').map((s) => s.trim()).filter(Boolean);
if (!TOKEN) { console.error('缺少 AGENT_TOKEN / --token='); process.exit(2); }
const auth = { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json' };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let models = FORCE_MODELS.slice();
let stopping = false;
process.on('SIGINT', () => { stopping = true; process.exit(0); });
process.on('SIGTERM', () => { stopping = true; process.exit(0); });
const log = (...a) => console.log(new Date().toISOString(), ...a);

async function syncModels() {
  if (FORCE_MODELS.length) return true;
  try {
    const ctl = AbortSignal.timeout(4000);
    const r = await fetch(`${OLLAMA}/v1/models`, { signal: ctl });
    if (!r.ok) throw new Error(`Ollama HTTP ${r.status}`);
    const j = await r.json();
    const ids = (j.data || []).map((m) => m.id).filter(Boolean);
    models = [...new Set(ids)];
    return true;
  } catch (e) {
    log('sync Ollama models failed:', e.message);
    models = [];
    return false;
  }
}

async function runJob(job) {
  const headers = { 'content-type': 'application/json' };
  if (job.headers && job.headers['content-type']) headers['content-type'] = job.headers['content-type'];
  const path = String(job.path || '').replace(/^\/+/, '');
  const init = { method: job.method || 'POST', headers };
  if (job.body) init.body = Buffer.from(job.body, 'base64');
  try {
    const r = await fetch(`${OLLAMA}/v1/${path}`, init);
    const buf = Buffer.from(await r.arrayBuffer());
    const ct = r.headers.get('content-type') || 'application/json; charset=utf-8';
    return { id: job.id, status: r.status, headers: { 'content-type': ct }, bodyBase64: buf.toString('base64') };
  } catch (e) {
    return { id: job.id, error: String(e.message || e) };
  }
}

async function loop() {
  let backoff = 1000;
  log(`agent ${NAME} -> ${CENTER} ollama=${OLLAMA}`);
  while (!stopping) {
    try {
      await syncModels();
      const r = await fetch(`${CENTER}/agent/poll`, { method: 'POST', headers: auth, body: JSON.stringify({ name: NAME, models }), signal: AbortSignal.timeout(35000) });
      if (r.status === 401) throw new Error('agent token 被网关拒绝');
      if (!r.ok) throw new Error(`poll HTTP ${r.status}`);
      backoff = 1000;
      const { job } = await r.json();
      if (!job) continue;
      log(`job ${job.id} ${job.method} /v1/${job.path}`);
      const result = await runJob(job);
      await fetch(`${CENTER}/agent/result`, { method: 'POST', headers: auth, body: JSON.stringify(result), signal: AbortSignal.timeout(30000) });
    } catch (e) {
      log('agent error:', e.message, `retry ${backoff}ms`);
      await sleep(backoff);
      backoff = Math.min(15000, backoff * 2);
    }
  }
}
loop();
