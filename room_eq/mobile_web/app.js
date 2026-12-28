"use strict";

const byId = id => document.getElementById(id);
const buttons = document.querySelectorAll("[data-action]");
const AudioEngine = window.AudioContext || window.webkitAudioContext;
const requests = new Set();
let token = location.hash.slice(1);
history.replaceState(null, "", location.pathname);
let paired = false, closed = false, ready = false, pending = false;
let stream, engine, recorder, wakeLock, take, pollTimer;
let state = {}, lastPeak = -Infinity, lastMeter = 0;

async function post(path, payload, timeout = 4000) {
  const binary = payload instanceof Float32Array;
  const headers = {Authorization: "Bearer " + token};
  if (payload) headers["Content-Type"] = binary ? "application/octet-stream" : "application/json";
  const controller = new AbortController();
  requests.add(controller);
  const timer = setTimeout(() => controller.abort(), timeout);
  try {
    const response = await fetch(path, {
      method: "POST", headers, cache: "no-store", credentials: "omit", redirect: "error",
      keepalive: path === "/disconnect", signal: controller.signal,
      body: binary ? payload : JSON.stringify(payload)
    });
    const reply = await response.json();
    if (!response.ok) throw new Error(reply.error || "电脑未接受请求，请查看工作台。");
    return reply;
  } finally {
    requests.delete(controller);
    clearTimeout(timer);
  }
}

function warning(text) {
  byId("notice").textContent = text;
  byId("notice").hidden = !text;
}

function disconnect(reason = "已断开连接", cause = "closed") {
  if (closed) return;
  closed = true;
  ready = false;
  clearTimeout(pollTimer);
  requests.forEach(controller => controller.abort());
  if (paired) post("/disconnect", {reason: cause}).catch(() => {});
  token = "";
  take = null;
  recorder?.disconnect();
  stream?.getTracks().forEach(track => track.stop());
  engine?.close().catch(() => {});
  wakeLock?.release().catch(() => {});
  byId("link").textContent = "离线";
  byId("link").classList.remove("online");
  byId("pair-check").hidden = true;
  byId("console").hidden = byId("permission").hidden = byId("disconnect").hidden = true;
  if (byId("confirm").open) byId("confirm").close();
  byId("welcome").hidden = false;
  byId("headline").textContent = reason;
  byId("intro").textContent = "请在电脑上重新打开手机测量，用手机浏览器扫描新二维码。";
  warning("");
}

byId("disconnect").onclick = () => disconnect();
window.addEventListener("pagehide", () => disconnect());
document.addEventListener("visibilitychange", () => {
  if (document.hidden && stream) disconnect("页面已离开前台，采集已停止", "background");
});

// The server can request recording only after the user has enabled the mic.
// Acknowledge /started only when the worklet has captured its first block.
function followCapture(request) {
  if (take && take.id !== request?.id) {
    recorder.port.postMessage({op: "discard", id: take.id});
    take = null;
  }
  if (request?.phase === "start" && !take && ready) {
    if (!(request.seconds > 0 && request.seconds <= 60)) return disconnect("录音时长无效");
    take = {id: request.id, phase: "arming"};
    const samples = new Float32Array(Math.ceil(request.seconds * engine.sampleRate));
    recorder.port.postMessage({op: "start", id: take.id, samples}, [samples.buffer]);
  } else if (request?.phase === "stop" && take?.phase === "recording") {
    take.phase = "upload";
    recorder.port.postMessage({op: "stop", id: take.id});
  }
  byId("phase").textContent = take ? (take.phase === "upload" ? "回传录音" : "采集中") : "监听中";
}

async function onAudio({data}) {
  if (closed) return;
  if (data.op === "peak") {
    lastMeter = performance.now();
    lastPeak = 20 * Math.log10(data.value);
    drawMeter();
    return;
  }
  const current = take;
  if (!current || current.id !== data.id) return;
  try {
    if (data.op === "gap") {
      disconnect("录音中断或超时，请重新测量");
    } else if (data.op === "started") {
      current.phase = "recording";
      await post("/started", {id: data.id});
    } else if (data.op === "pcm") {
      await post("/pcm/" + encodeURIComponent(data.id), data.samples.subarray(0, data.used), 25000);
    }
  } catch {
    if (take === current) disconnect("录音传输失败，请检查局域网");
  }
}

function describeProcessing(settings) {
  const stateOf = key => settings[key] === false ? "已关" : settings[key] === true ? "开启" : "未知";
  return ["自动增益" + stateOf("autoGainControl"), "降噪" + stateOf("noiseSuppression"),
          "回声消除" + stateOf("echoCancellation")].join(" · ");
}

byId("enable").onclick = async () => {
  byId("enable").disabled = true;
  byId("enable").textContent = "等待麦克风授权…";
  try {
    engine = new AudioEngine();
    const resumed = engine.resume();
    const microphone = await navigator.mediaDevices.getUserMedia({audio: {
      channelCount: 1, sampleRate: {ideal: 48000},
      autoGainControl: false, noiseSuppression: false, echoCancellation: false
    }});
    if (closed) return microphone.getTracks().forEach(track => track.stop());
    stream = microphone;
    await resumed;
    const rate = engine.sampleRate;
    if (![44100, 48000].includes(rate)) return disconnect("请使用 44.1 或 48 kHz 输入设备");
    const track = stream.getAudioTracks()[0];
    const device = Array.from(track.label.replace(/[\p{C}\p{Z}]/gu, " ").trim()).slice(0, 100).join("") || "手机麦克风";
    const processing = describeProcessing(track.getSettings());
    const interrupted = () => disconnect("麦克风中断，测量已停止");
    track.onended = track.onmute = interrupted;
    engine.onstatechange = () => {
      if (engine.state !== "running") interrupted();
    };
    await engine.audioWorklet.addModule("/recorder.js");
    recorder = new AudioWorkletNode(engine, "phone-recorder", {
      channelCount: 1, channelCountMode: "explicit", outputChannelCount: [1]
    });
    recorder.port.onmessage = onAudio;
    recorder.onprocessorerror = interrupted;
    engine.createMediaStreamSource(stream).connect(recorder).connect(engine.destination);
    if (closed || document.hidden || track.muted || track.readyState !== "live") return interrupted();
    await post("/ready", {rate, device, processing});
    if (closed) return;
    ready = true;
    lastMeter = performance.now();
    byId("device").textContent = device;
    byId("processing").textContent = processing;
    byId("format").textContent = rate / 1000 + " kHz · 单声道 · " +
      (/未知|开启/.test(processing) ? "请检查录音处理" : "查看录音设置");
    byId("welcome").hidden = true;
    byId("console").hidden = false;
    render();
    drawMeter();
    if (navigator.wakeLock) {
      navigator.wakeLock.request("screen").then(lock => {
        if (closed) lock.release();
        else wakeLock = lock;
      }).catch(() => {});
    }
  } catch (error) {
    const denied = error.name === "NotAllowedError";
    disconnect(denied ? "请在浏览器中允许麦克风权限" : "无法启用麦克风，请检查设备和浏览器",
               denied ? "microphone" : "closed");
  }
};

const prompts = {
  main: "请将手机放在主听位耳朵高度。测量成功后会替换原有测点。",
  level: "请保持安静，准备检查电平。",
  left: "面向音箱，将手机从主听位向左平移 15–20 cm。",
  right: "面向音箱，将手机从主听位向右平移 15–20 cm。",
  verify: "请将手机放回原主听位，保持相同高度和朝向。"
};

function updateButtons() {
  const actions = state.actions || [];
  for (const button of buttons) button.disabled = pending || !ready || !actions.includes(button.dataset.action);
  byId("cancel").hidden = !actions.includes("cancel");
}

function ask(action) {
  const dialog = byId("confirm");
  const apply = action === "apply";
  byId("question").textContent = apply ? "应用到电脑系统 EQ？" : "准备播放测试音？";
  byId("detail").textContent = apply ? "请在电脑上完成最终确认。断开手机后，已应用的 EQ 将继续生效。" :
    prompts[action] + "电脑将外放测试音，请先调低音量。";
  byId("proceed").textContent = apply ? "申请应用" : "开始";
  return new Promise(resolve => {
    dialog.onclose = () => resolve(dialog.returnValue === "yes");
    byId("back").onclick = () => dialog.close("no");
    byId("proceed").onclick = () => dialog.close("yes");
    dialog.returnValue = "no";
    dialog.showModal();
  });
}

async function sendAction(action) {
  if (pending || closed || !ready) return;
  pending = true;
  updateButtons();
  warning("");
  try {
    if ((prompts[action] || action === "apply") && !await ask(action)) return;
    if (closed || !state.actions?.includes(action)) return;
    await post("/action", {action});
    await new Promise(resolve => setTimeout(resolve, 600));
  } catch (error) {
    if (!closed) warning(error.message || "操作未完成，请检查电脑状态。");
  } finally {
    pending = false;
    updateButtons();
  }
}

for (const button of buttons) button.onclick = () => sendAction(button.dataset.action);

function render() {
  byId("pair-check").hidden = !paired || !!state.approved;
  byId("speaker").textContent = byId("output").textContent = state.output || "请在电脑上选择音箱";
  if (!ready) return;
  byId("position").textContent = [state.point, state.channel].filter(Boolean).join(" · ");
  const status = state.status || "先测主听位，测量中请保持手机在前台。";
  if (byId("status").textContent !== status) byId("status").textContent = status;
  byId("level").textContent = state.level || "";
  byId("level").hidden = !state.level;
  byId("progress").value = state.progress || 0;
  byId("progress").hidden = !state.actions?.includes("cancel");
  updateButtons();
  drawChart();
}

async function poll() {
  try {
    state = await post("/poll");
    if (closed) return;
    if (ready && performance.now() - lastMeter > 3000) return disconnect("麦克风没有传回采样");
    followCapture(state.capture);
    render();
    pollTimer = setTimeout(poll, 300);
  } catch {
    disconnect("与电脑的连接已中断");
  }
}

async function connect() {
  if (!token) return disconnect("缺少配对码");
  if (!window.isSecureContext || !navigator.mediaDevices?.getUserMedia || !AudioEngine ||
      !window.AudioWorkletNode || !byId("confirm").showModal) {
    return disconnect("请用支持 HTTPS 麦克风录音的浏览器打开");
  }
  try {
    const reply = await post("/pair");
    if (closed) return;
    token = reply.token;
    byId("pair-number").textContent = reply.number;
    byId("pair-check").hidden = false;
    paired = true;
    byId("link").classList.add("online");
    byId("link").textContent = "已配对";
    byId("headline").textContent = "用手机测量电脑音箱";
    byId("intro").textContent = "请将手机放在主听位耳朵高度，保持麦克风无遮挡。测量期间请勿锁屏或切换应用。";
    byId("permission").hidden = byId("disconnect").hidden = false;
    poll();
  } catch {
    disconnect("配对失败或二维码已过期");
  }
}

function surface(id) {
  const canvas = byId(id);
  const width = canvas.clientWidth, height = canvas.clientHeight;
  const scale = window.devicePixelRatio || 1;
  if (canvas.width !== Math.round(width * scale)) canvas.width = Math.round(width * scale);
  if (canvas.height !== Math.round(height * scale)) canvas.height = Math.round(height * scale);
  const ctx = canvas.getContext("2d");
  ctx.setTransform(scale, 0, 0, scale, 0, 0);
  ctx.clearRect(0, 0, width, height);
  ctx.font = "11px system-ui";
  return {ctx, width, height};
}

function drawMeter() {
  if (!ready) return;
  byId("peak").textContent = lastPeak < -100 ? "−∞" : lastPeak.toFixed(1);
  const {ctx, width} = surface("meter");
  for (let i = 0; i < 60; i++) {
    ctx.fillStyle = lastPeak <= i - 60 ? "#315060" : i < 48 ? "#78f1d9" : i < 57 ? "#f5c673" : "#ff9483";
    ctx.fillRect(i * width / 60, 0, width / 60 - 1.4, 10);
  }
  ctx.fillStyle = "#aebfd3";
  for (const n of [0, 12, 24, 36, 48, 60]) {
    ctx.textAlign = n === 0 ? "left" : n === 60 ? "right" : "center";
    ctx.fillText(String(n - 60), width * n / 60, 29);
  }
}

const traces = [
  ["raw", "实测", "#78f1d9"], ["target", "目标", "#f5c673"],
  ["eq", "预估", "#87b7ff"], ["verified", "复测", "#ffab66"]
];
let pointer = null, lastChart = "";

function drawChart(force = false) {
  const curve = state.curve;
  const key = JSON.stringify(curve);
  if (!force && key === lastChart) return;
  lastChart = key;
  byId("plot").hidden = !curve?.hz?.length;
  byId("empty").hidden = !byId("plot").hidden;
  if (byId("plot").hidden) return;
  const {ctx, width, height} = surface("chart");
  const hz = curve.hz;
  const visible = traces.filter(([id]) => curve[id]?.length === hz.length);
  const db = visible.flatMap(([id]) => curve[id]).filter(Number.isFinite);
  const low = Math.floor(Math.min(-12, ...db) / 6) * 6;
  const high = Math.ceil(Math.max(12, ...db) / 6) * 6;
  const left = 29, top = 10, right = width - 12, bottom = height - 26;
  const x = f => left + Math.log10(f / 20) / 3 * (right - left);
  const y = d => top + (high - d) / (high - low) * (bottom - top);
  ctx.fillStyle = "#aebfd3";
  ctx.textAlign = "right";
  const step = Math.ceil((high - low) / 36) * 6;
  for (let n = Math.ceil(low / step) * step; n <= high; n += step) {
    ctx.fillStyle = n === 0 ? "#56758d" : "#29425d";
    ctx.fillRect(left, y(n), right - left, 1);
    ctx.fillStyle = "#aebfd3";
    ctx.fillText(String(n), left - 5, y(n) + 4);
  }
  ctx.textAlign = "center";
  for (const f of [20, 100, 500, 2000, 10000, 20000]) {
    ctx.fillStyle = "#29425d";
    ctx.fillRect(x(f), top, 1, bottom - top);
    ctx.fillStyle = "#aebfd3";
    ctx.fillText(f >= 1000 ? (f / 1000) + "k" : String(f), x(f), height - 8);
  }
  let idx = null;
  if (pointer !== null) {
    idx = hz.reduce((best, f, i) => Math.abs(x(f) - pointer) < Math.abs(x(hz[best]) - pointer) ? i : best, 0);
    ctx.fillStyle = "#a4d9f4";
    ctx.fillRect(x(hz[idx]), top, 1, bottom - top);
  }
  const legend = byId("legend");
  legend.textContent = idx === null ? "" : Math.round(hz[idx]) + " Hz";
  for (const [id, label, color] of visible) {
    ctx.strokeStyle = color;
    ctx.lineWidth = 1.65;
    ctx.setLineDash(id === "target" ? [4, 4] : []);
    ctx.beginPath();
    hz.forEach((f, i) => {
      if (f >= 20 && f <= 20000 && Number.isFinite(curve[id][i])) ctx.lineTo(x(f), y(curve[id][i]));
    });
    ctx.stroke();
    const item = document.createElement("span");
    item.className = id;
    item.textContent = label + (idx !== null && Number.isFinite(curve[id][idx]) ? " " + curve[id][idx].toFixed(1) + " dB" : "");
    legend.append(item);
  }
}

const chart = byId("chart");
chart.onpointerdown = chart.onpointermove = event => {
  pointer = event.clientX - chart.getBoundingClientRect().left;
  drawChart(true);
};
chart.onpointerleave = chart.onpointercancel = () => {
  pointer = null;
  drawChart(true);
};
window.addEventListener("resize", () => {
  if (ready) {
    drawMeter();
    drawChart(true);
  }
});
connect();
