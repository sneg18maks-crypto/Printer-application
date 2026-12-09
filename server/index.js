'use strict';
/**
 * Сервер-посредник для Render.
 *   Приложение  <—HTTPS/WSS—>  этот сервер  <—WSS—>  ESP32-CAM (дома)  <—HTTP—>  принтер
 * Принтер напрямую из интернета недоступен, поэтому ESP32 сама подключается сюда
 * и выполняет запросы к принтеру в локальной сети.
 */
const express = require('express');
const http = require('http');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const multer = require('multer');
const { WebSocketServer } = require('ws');

const PORT = process.env.PORT || 3000;
const API_TOKEN = process.env.API_TOKEN;
const DEVICE_TOKEN = process.env.DEVICE_TOKEN;
const SN = process.env.PRINTER_SN || '';
const CHECK = process.env.PRINTER_CHECK_CODE || '';
const TL_SEC = parseInt(process.env.TIMELAPSE_SEC || '60', 10); // период кадров таймлапса
const STREAM_FPS = parseInt(process.env.STREAM_FPS || '4', 10); // fps живого видео

if (!API_TOKEN || !DEVICE_TOKEN) {
  console.error('Задай переменные окружения API_TOKEN и DEVICE_TOKEN');
  process.exit(1);
}

const UP_DIR = '/tmp/uploads';
const TL_DIR = '/tmp/timelapse';
fs.mkdirSync(UP_DIR, { recursive: true });
fs.mkdirSync(TL_DIR, { recursive: true });

const app = express();
app.use(express.json());

// ---------- состояние ----------
let device = null; // WebSocket ESP32
let deviceInfo = {};
const clients = new Set(); // WebSocket'ы приложений
let lastFrame = null;
let lastDetail = null;
let lastMessage = null;
let streamOn = false;
let expectSnap = false;
let uploading = null;
const pending = new Map(); // id -> {resolve,reject,timer}
const uploads = new Map(); // id -> {path,size,name}
let prevActive = false;
let lastPoll = 0;
let lastSnapAt = 0;
let tlCount = 0;

// ---------- утилиты ----------
const wrap = (fn) => (req, res) =>
  fn(req, res).catch((e) => res.status(502).json({ error: e.message }));

function auth(req, res, next) {
  const t = req.headers['x-token'] || req.query.token;
  if (t === API_TOKEN) return next();
  res.status(401).json({ error: 'unauthorized' });
}

function deviceSend(obj) {
  if (device && device.readyState === 1) {
    device.send(JSON.stringify(obj));
    return true;
  }
  return false;
}

function deviceCall(msg, timeout = 15000) {
  return new Promise((resolve, reject) => {
    if (!device) return reject(new Error('ESP32 не в сети'));
    const id = crypto.randomUUID();
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error('ESP32 не ответила (таймаут)'));
    }, timeout);
    pending.set(id, { resolve, reject, timer });
    deviceSend({ ...msg, id });
  });
}

// POST-запрос к принтеру через ESP32; serialNumber и checkCode подставляем здесь
async function printer(p, body = {}) {
  const r = await deviceCall({
    type: 'printer_post',
    path: p,
    body: { serialNumber: SN, checkCode: CHECK, ...body },
  });
  let json = null;
  try {
    json = JSON.parse(r.body);
  } catch (_) {}
  return { http: r.status, json, raw: r.body };
}

function toApps(obj) {
  const s = JSON.stringify(obj);
  for (const c of clients) if (c.readyState === 1) c.send(s);
}

function toWatchers(buf) {
  for (const c of clients) {
    if (c.watch && c.readyState === 1 && c.bufferedAmount < 500000) {
      c.send(buf, { binary: true });
    }
  }
}

function updateStream() {
  const want = [...clients].some((c) => c.watch);
  if (want !== streamOn) {
    streamOn = want;
    deviceSend({ type: 'stream', on: want, fps: STREAM_FPS });
  }
}

// ---------- таймлапс ----------
function clearTimelapse() {
  for (const f of fs.readdirSync(TL_DIR)) fs.unlink(path.join(TL_DIR, f), () => {});
  tlCount = 0;
}

function saveSnap(buf) {
  const name = String(tlCount).padStart(5, '0') + '.jpg';
  tlCount++;
  fs.writeFile(path.join(TL_DIR, name), buf, () => {});
}

const ACTIVE = new Set(['printing', 'paused', 'pausing', 'heating', 'calibrate_doing', 'busy']);

function trackJob(d) {
  const st = String(d.status || '').toLowerCase();
  const active = ACTIVE.has(st);
  if (active && !prevActive) clearTimelapse(); // началась новая печать
  prevActive = active;
  if (st === 'printing' && Date.now() - lastSnapAt >= TL_SEC * 1000 && tlCount < 5000) {
    lastSnapAt = Date.now();
    deviceSend({ type: 'snap' });
  }
}

// ---------- опрос статуса принтера ----------
async function poll() {
  if (!device || uploading) return;
  const now = Date.now();
  if (clients.size === 0 && now - lastPoll < 20000) return; // без зрителей опрашиваем редко
  lastPoll = now;
  try {
    const r = await printer('/detail');
    lastMessage = r.json ? r.json.message || null : 'Нет ответа принтера';
    if (r.json && r.json.detail) {
      lastDetail = r.json.detail;
      trackJob(lastDetail);
    } else {
      lastDetail = null;
    }
  } catch (e) {
    lastDetail = null;
    lastMessage = e.message;
  }
  toApps({ type: 'status', device: !!device, detail: lastDetail, message: lastMessage });
}
setInterval(poll, 3000);

// ---------- REST ----------
app.get('/', (req, res) => res.send('printer bridge'));
app.get('/health', (req, res) => res.send('ok'));

app.get('/api/status', auth, (req, res) =>
  res.json({ device: !!device, info: deviceInfo, detail: lastDetail, message: lastMessage, streaming: streamOn })
);

// сырой ответ принтера — удобно для отладки
app.get('/api/debug/detail', auth, wrap(async (req, res) => res.json(await printer('/detail'))));

app.get('/snapshot.jpg', auth, (req, res) => {
  if (!lastFrame) return res.status(404).end();
  res.type('jpeg').send(lastFrame);
});

app.post('/api/job', auth, wrap(async (req, res) => {
  const a = req.body.action;
  if (!['pause', 'continue', 'cancel'].includes(a)) return res.status(400).json({ error: 'bad action' });
  res.json(await printer('/control', { payload: { cmd: 'jobCtl_cmd', args: { jobID: '', action: a } } }));
}));

app.post('/api/temp', auth, wrap(async (req, res) => {
  const d = lastDetail || {};
  const nozzle = req.body.nozzle ?? d.rightTargetTemp ?? 0;
  const bed = req.body.bed ?? d.platTargetTemp ?? 0;
  if (!Number.isFinite(nozzle) || !Number.isFinite(bed) || nozzle < 0 || nozzle > 280 || bed < 0 || bed > 110) {
    return res.status(400).json({ error: 'температура вне диапазона (сопло 0–280, стол 0–110)' });
  }
  res.json(await printer('/control', {
    payload: { cmd: 'temperatureCtl_cmd', args: { platformTemp: bed, rightTemp: nozzle, chamberTemp: 0 } },
  }));
}));

app.post('/api/light', auth, wrap(async (req, res) => {
  res.json(await printer('/control', {
    payload: { cmd: 'lightControl_cmd', args: { status: req.body.on ? 'open' : 'close' } },
  }));
}));

app.post('/api/files', auth, wrap(async (req, res) => res.json(await printer('/gcodeList'))));

app.post('/api/print', auth, wrap(async (req, res) => {
  const name = String(req.body.fileName || '');
  if (!name) return res.status(400).json({ error: 'fileName?' });
  res.json(await printer('/printGcode', {
    fileName: name,
    levelingBeforePrint: !!req.body.leveling,
    flowCalibration: false,
    firstLayerInspection: false,
    timeLapseVideo: false,
  }));
}));

// ---- загрузка файла: телефон -> сервер -> ESP32 -> принтер ----
const upload = multer({ dest: UP_DIR });

function finishUpload(m) {
  const u = uploads.get(m.id);
  if (u) {
    fs.unlink(u.path, () => {});
    uploads.delete(m.id);
  }
  if (uploading === m.id) uploading = null;
  toApps({ type: 'upload', id: m.id, state: m.ok ? 'done' : 'error', message: m.msg || '' });
}

app.post('/api/upload', auth, upload.single('file'), (req, res) => {
  const f = req.file;
  if (!f) return res.status(400).json({ error: 'нет файла' });
  const drop = () => fs.unlink(f.path, () => {});
  if (!device) { drop(); return res.status(503).json({ error: 'ESP32 не в сети' }); }
  if (uploading) { drop(); return res.status(409).json({ error: 'уже идёт другая загрузка' }); }
  const name = path.basename(req.body.name || f.originalname).replace(/[^A-Za-z0-9._-]+/g, '_');
  if (!/\.(gcode|3mf)$/i.test(name)) { drop(); return res.status(400).json({ error: 'нужен .gcode или .3mf' }); }

  const id = crypto.randomUUID();
  uploads.set(id, { path: f.path, size: f.size, name });
  uploading = id;
  const printNow = req.body.printNow === 'true';
  const leveling = req.body.leveling === 'true';

  deviceSend({
    type: 'upload',
    id,
    name,
    size: f.size,
    download: `/files/${id}?token=${DEVICE_TOKEN}`,
    headers: {
      serialNumber: SN,
      checkCode: CHECK,
      fileSize: String(f.size),
      printNow: String(printNow),
      levelingBeforePrint: String(leveling),
      flowCalibration: 'false',
      firstLayerInspection: 'false',
      timeLapseVideo: 'false',
      useMatlStation: 'false',
      gcodeToolCnt: '0',
      materialMappings: 'W10=', // base64("[]")
    },
  });
  setTimeout(() => { if (uploading === id) finishUpload({ id, ok: false, msg: 'таймаут' }); }, 20 * 60 * 1000);
  res.json({ id });
});

// ESP32 скачивает файл отсюда
app.get('/files/:id', (req, res) => {
  if (req.query.token !== DEVICE_TOKEN) return res.status(401).end();
  const u = uploads.get(req.params.id);
  if (!u) return res.status(404).end();
  res.setHeader('Content-Length', u.size);
  res.setHeader('Content-Type', 'application/octet-stream');
  fs.createReadStream(u.path).pipe(res);
});

// ---- таймлапс ----
app.get('/api/timelapse', auth, (req, res) => res.json({ count: tlCount, intervalSec: TL_SEC }));
app.get('/api/timelapse/:i', auth, (req, res) => {
  const i = parseInt(req.params.i, 10);
  if (!(i >= 0 && i < tlCount)) return res.status(404).end();
  res.sendFile(path.join(TL_DIR, String(i).padStart(5, '0') + '.jpg'));
});
app.delete('/api/timelapse', auth, (req, res) => { clearTimelapse(); res.json({ ok: true }); });

// ---------- WebSocket ----------
const server = http.createServer(app);
const dws = new WebSocketServer({ noServer: true, maxPayload: 4 * 1024 * 1024 });
const aws = new WebSocketServer({ noServer: true });

server.on('upgrade', (req, socket, head) => {
  const u = new URL(req.url, 'http://x');
  if (u.pathname === '/device' && u.searchParams.get('token') === DEVICE_TOKEN) {
    dws.handleUpgrade(req, socket, head, (ws) => dws.emit('connection', ws, req));
  } else if (u.pathname === '/app' && u.searchParams.get('token') === API_TOKEN) {
    aws.handleUpgrade(req, socket, head, (ws) => aws.emit('connection', ws, req));
  } else {
    socket.destroy();
  }
});

dws.on('connection', (ws) => {
  if (device && device !== ws) { try { device.terminate(); } catch (_) {} }
  device = ws;
  ws.missed = 0;
  ws.on('pong', () => (ws.missed = 0));
  streamOn = false;
  updateStream();
  toApps({ type: 'device', online: true });
  console.log('ESP32 connected');

  ws.on('message', (data, isBinary) => {
    if (isBinary) {
      lastFrame = data;
      if (expectSnap) { expectSnap = false; saveSnap(data); return; }
      toWatchers(data);
      return;
    }
    let m;
    try { m = JSON.parse(data.toString()); } catch (_) { return; }
    switch (m.type) {
      case 'hello': deviceInfo = m; break;
      case 'resp': {
        const p = pending.get(m.id);
        if (p) { clearTimeout(p.timer); pending.delete(m.id); p.resolve(m); }
        break;
      }
      case 'snap': expectSnap = true; break;
      case 'upload_progress':
        toApps({ type: 'upload', id: m.id, state: 'sending', sent: m.sent, total: m.total });
        break;
      case 'upload_done': finishUpload(m); break;
    }
  });

  ws.on('close', () => {
    if (device !== ws) return;
    device = null;
    streamOn = false;
    for (const [id, p] of pending) { clearTimeout(p.timer); p.reject(new Error('ESP32 отключилась')); pending.delete(id); }
    if (uploading) finishUpload({ id: uploading, ok: false, msg: 'ESP32 отключилась' });
    toApps({ type: 'device', online: false });
    console.log('ESP32 disconnected');
  });
});

aws.on('connection', (ws) => {
  ws.missed = 0;
  ws.watch = false;
  clients.add(ws);
  ws.on('pong', () => (ws.missed = 0));
  ws.send(JSON.stringify({ type: 'device', online: !!device }));
  ws.send(JSON.stringify({ type: 'status', device: !!device, detail: lastDetail, message: lastMessage }));
  ws.on('message', (data) => {
    let m;
    try { m = JSON.parse(data.toString()); } catch (_) { return; }
    if (m.type === 'watch') {
      ws.watch = !!m.on;
      updateStream();
      if (ws.watch && lastFrame) ws.send(lastFrame, { binary: true });
      poll();
    }
  });
  ws.on('close', () => { clients.delete(ws); updateStream(); });
});

// пинги, чтобы Render/прокси не рвали молчащие соединения
setInterval(() => {
  for (const ws of [device, ...clients]) {
    if (!ws) continue;
    if (ws.missed >= 3) { ws.terminate(); continue; }
    ws.missed++;
    try { ws.ping(); } catch (_) {}
  }
}, 25000);

server.listen(PORT, '0.0.0.0', () => console.log('listening on', PORT));
