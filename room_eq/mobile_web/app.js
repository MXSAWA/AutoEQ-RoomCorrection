"use strict";

const byId = id => document.getElementById(id);
const buttons = document.querySelectorAll("[data-action]");
const AudioEngine = window.AudioContext || window.webkitAudioContext;
const requests = new Set();
// The optional suffix is a TLS certificate fingerprint for native scanners.
let token = location.hash.slice(1).split(".", 1)[0];
history.replaceState(null, "", location.pathname);
let paired = false, closed = false, ready = false, pending = false;
let mic, wakeLock, take, pollTimer, countdownTimer;
const appleMobile = /iPhone|iPad|iPod/.test(navigator.userAgent) ||
  (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
let results = false;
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
    if (!response.ok) {
      const error = new Error(reply.error || "电脑未接受请求，请查看工作台。");
      error.status = response.status;
      throw error;
    }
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
  clearTimeout(countdownTimer);
  mic?.stop();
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
  if (document.hidden && mic?.stream) disconnect("页面已离开前台，采集已停止", "background");
});

// The server can request recording only after the user has enabled the mic.
// Acknowledge /started only when the worklet has captured its first block.
function followCapture(request) {
  if (!ready) return;
  if (take && take.id !== request?.id) {
    mic.recorder.port.postMessage({op: "discard", id: take.id});
    take = null;
  }
  if (request?.phase === "start" && !take && ready) {
    if (!(request.seconds > 0 && request.seconds <= 60)) return disconnect("录音时长无效");
    take = {id: request.id, phase: "arming"};
    const samples = new Float32Array(Math.ceil(request.seconds * mic.engine.sampleRate));
    mic.recorder.port.postMessage({op: "start", id: take.id, samples}, [samples.buffer]);
  } else if (request?.phase === "stop" && take?.phase === "recording") {
    take.phase = "upload";
    mic.recorder.port.postMessage({op: "stop", id: take.id});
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
  if (!current || current.id !== data.id || !mic.check()) return;
  try {
    if (data.op === "gap") {
      disconnect("录音中断或超时，请重新测量", "interrupted");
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


const interrupted = {
  input: "麦克风或录音设置已改变，请重新测量",
  interrupted: "音频输入中断，已停止测量",
  background: "页面已离开前台，采集已停止"
};

function permission(status) {
  post("/permission", {state: status}).catch(() => {});
}

byId("enable").onclick = async () => {
  if (mic || closed || document.hidden) return;
  const enable = byId("enable");
  const errorLabel = byId("permission-error");
  enable.disabled = true;
  enable.textContent = "等待麦克风授权…";
  errorLabel.hidden = true;
  mic = new PhoneMicrophone(onAudio, cause => disconnect(interrupted[cause], cause));
  let info;
  try {
    const opening = mic.open();
    permission("starting");
    info = await opening;
  } catch (error) {
    mic.stop();
    mic = null;
    if (closed) return;
    const denied = error.name === "NotAllowedError";
    const noAudio = error.message === "noaudio";
    permission(denied ? "denied" : noAudio ? "noaudio" : "unavailable");
    errorLabel.textContent = denied
      ? (appleMobile ? "在 Safari 的页面菜单中打开「网站设置」，允许使用麦克风后重试。若页面刷新，请在电脑上重新配对。"
                     : "请在浏览器的网站权限中允许麦克风，然后重试。")
      : error.message === "rate" ? "请断开外接音频设备，改用 44.1 或 48 kHz 输入。"
      : noAudio ? "没有收到连续音频。请结束通话并保持页面在前台，然后重试。"
      : "麦克风暂不可用。请结束其他录音或通话，再用系统浏览器重试。";
    errorLabel.hidden = false;
    enable.textContent = "重试麦克风";
    enable.disabled = false;
    return;
  }
  try {
    await post("/ready", info);
  } catch {
    return disconnect("未能确认麦克风状态，请重新配对");
  }
  if (closed || !mic.check()) return;
  ready = true;
  const {rate, device, processing} = info;
  byId("device").textContent = device;
  byId("processing").textContent = processing;
  byId("format").textContent = rate / 1000 + " kHz · 单声道 · " +
    (/未知|开启/.test(processing) ? "请检查录音处理" : "麦克风信息");
  if (/bluetooth|airpods|耳机|蓝牙|headset/i.test(device)) {
    byId("route-warning").textContent = "当前可能使用耳机麦克风。请断开耳机后重新配对。";
    byId("route-warning").hidden = false;
  }
  byId("permission").hidden = true;
  byId("headline").textContent = "麦克风已就绪";
  byId("intro").textContent = "还差一步，请在电脑上确认。";
  byId("console").hidden = false;
  render();
  drawMeter();
  if (navigator.wakeLock) {
    navigator.wakeLock.request("screen").then(lock => {
      if (closed) return lock.release();
      wakeLock = lock;
      const label = byId("awake");
      label.textContent = "已请求保持亮屏，请保持页面在前台。";
      lock.addEventListener("release", () => { label.textContent = "请保持页面在前台，勿锁屏。"; });
    }).catch(() => {});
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
  for (const button of buttons) button.disabled = pending || !ready || !state.approved || !actions.includes(button.dataset.action);
  byId("remeasure").disabled = pending || !actions.includes("main");
  byId("cancel").hidden = !actions.includes("cancel");
}

function ask(action) {
  const dialog = byId("confirm");
  const apply = action === "apply";
  const proceed = byId("proceed");
  const counter = byId("countdown");
  const title = byId("question");
  const detail = byId("detail");
  const output = state.output;
  const points = state.points;
  title.textContent = apply ? "应用到电脑系统 EQ？" : "准备播放测试音？";
  detail.textContent = apply ? "请在电脑上完成最终确认。断开手机后，已应用的 EQ 将继续生效。" :
    prompts[action] + "电脑将外放测试音，请先调低音量。";
  proceed.hidden = false;
  counter.hidden = true;
  proceed.textContent = apply ? "申请应用" : "3 秒后开始";
  return new Promise(resolve => {
    const valid = () => !closed && !document.hidden && state.approved && state.actions?.includes(action)
      && state.output === output && state.points === points;
    dialog.onclose = () => {
      clearTimeout(countdownTimer);
      resolve(dialog.returnValue === "yes" && valid());
    };
    byId("back").onclick = () => dialog.close("no");
    proceed.onclick = () => {
      if (apply) return dialog.close("yes");
      title.textContent = "请放稳手机";
      detail.textContent = "保持安静，测量期间请勿触碰手机。";
      proceed.hidden = true;
      counter.hidden = false;
      const end = performance.now() + 3000;
      const tick = () => {
        if (!dialog.open) return;
        const ms = end - performance.now();
        if (!valid() || ms < -1000 || performance.now() - lastMeter > 2500) {
          warning("测量条件已改变，请检查后重新开始。");
          return dialog.close("no");
        }
        if (ms <= 0) return dialog.close("yes");
        counter.textContent = Math.ceil(ms / 1000);
        countdownTimer = setTimeout(tick, Math.min(250, ms));
      };
      tick();
    };
    dialog.returnValue = "no";
    dialog.showModal();
  });
}

async function sendAction(action) {
  if (pending || closed || !ready || !state.approved) return;
  pending = true;
  updateButtons();
  warning("");
  try {
    if ((prompts[action] || action === "apply") && !await ask(action)) return;
    if (closed || !mic.check() || !state.actions?.includes(action)) return;
    await post("/action", {action});
    // A cancellation must be available as soon as the PC starts a sweep.
    if (!prompts[action]) await new Promise(resolve => setTimeout(resolve, 600));
  } catch (error) {
    if (!closed) warning(error.message || "操作未完成，请检查电脑状态。");
  } finally {
    pending = false;
    updateButtons();
  }
}

for (const button of buttons) button.onclick = () => sendAction(button.dataset.action);


function chooseTab(showResults) {
  results = showResults;
  byId("tab-measure").setAttribute("aria-pressed", String(!results));
  byId("tab-results").setAttribute("aria-pressed", String(results));
  render();
  if (results) drawChart(true);
}
byId("tab-results").onclick = byId("to-results").onclick = () => chooseTab(true);
byId("tab-measure").onclick = () => chooseTab(false);
byId("remeasure").onclick = () => sendAction("main");

const positions = [
  ["main", "主听位", "手机固定在耳朵高度，麦克风无遮挡。首次测量会自动检查电平。", 150],
  ["left", "补测左侧（可选）", "可直接调音，或面向音箱向左平移 15–20 cm，保持高度和朝向。", 54],
  ["right", "补测右侧（可选）", "面向音箱，从左侧移回中心，再向右平移 15–20 cm。", 246]
];

function positionGuide() {
  const count = state.points || 0;
  const active = state.measuring;
  const current = state.point || "";
  const index = active ? (state.verifying ? 0 : current.includes("左") ? 1 : current.includes("右") ? 2 : 0)
    : count % 3;
  const [id, name, instruction, x] = positions[index];
  byId("position").textContent = active ? current || "主听位" : count === 3 ? "三点测量完成" : name;
  byId("count").textContent = count ? "已测 " + count + " 处" : "单点即可调音";
  byId("placement").textContent = active ? "请勿移动手机，保持页面在前台。" :
    count === 3 ? "已采集主听位和两侧测点，可查看频响并调音。" : instruction;
  byId("room").hidden = count === 3 && !active;
  byId("phone").setAttribute("transform", "translate(" + x + " 80)");
  for (const [i, [key]] of positions.entries()) {
    byId("spot-" + key).classList.toggle("done", i < count);
    document.querySelector('[data-action="' + key + '"]').hidden = active || count === 3 || key !== id;
  }
  byId("speaker-l").classList.toggle("playing", !!active && state.channel === "左声道");
  byId("speaker-r").classList.toggle("playing", !!active && state.channel === "右声道");
  byId("to-results").hidden = active || !count;
  byId("to-results").classList.toggle("primary", count === 3);
  byId("remeasure").hidden = !count;
  document.querySelector(".tools").hidden = !!active;
}

function render() {
  byId("pair-check").hidden = !paired || !!state.approved;
  byId("speaker").textContent = byId("output").textContent = state.output || "请在电脑上选择音箱";
  if (!ready) return;
  byId("welcome").hidden = !!state.approved;
  byId("approve").hidden = !!state.approved;
  byId("authorized").hidden = document.querySelector("nav").hidden = !state.approved;
  byId("link").textContent = state.approved ? "已连接" : "待电脑确认";
  if (!state.approved) return;
  byId("measure").hidden = results;
  byId("results").hidden = !results;
  positionGuide();
  byId("activity").hidden = !state.measuring;
  if (state.measuring) {
    byId("current-step").textContent = [state.verifying ? "主听位复测" : state.point, state.channel]
      .filter(Boolean).join(" · ") || "正在测量";
  }
  const status = state.status || "先测主听位，测量中请保持手机在前台。";
  if (byId("status").textContent !== status) byId("status").textContent = status;
  byId("level").textContent = state.level || "";
  byId("level").hidden = !state.level;
  byId("progress").value = state.progress || 0;
  updateButtons();
  if (results) drawChart();
}

async function poll(retry = false) {
  try {
    state = await post("/poll");
  } catch (error) {
    // A permission sheet may stall an in-flight poll. Retry only before
    // capture is enabled and never replay actions or audio uploads.
    if (!closed && !ready && !retry && !error.status) {
      pollTimer = setTimeout(() => poll(true), 300);
      return;
    }
    return disconnect(error.status === 401 ? "配对已失效，请重新扫码" : "与电脑的连接已中断");
  }
  if (closed || (ready && !mic.check())) return;
  if (ready && performance.now() - lastMeter > 3000) return disconnect("麦克风没有传回采样", "interrupted");
  try {
    if (state.approved) followCapture(state.capture);
    render();
    pollTimer = setTimeout(poll, 300);
  } catch {
    disconnect("无法继续测量，请重新配对", "interrupted");
  }
}

async function connect() {
  if (!token) return disconnect("缺少配对码");
  if (!window.isSecureContext) return disconnect("当前连接未获得浏览器信任，请核对电脑证书");
  if (!navigator.mediaDevices?.getUserMedia || !AudioEngine ||
      !window.AudioWorkletNode || !byId("confirm").showModal) {
    return disconnect(appleMobile ? "请用支持录音的新版 Safari 打开" : "请用支持 HTTPS 麦克风录音的浏览器打开");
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
    byId("headline").textContent = appleMobile ? "用 iPhone 测量音箱" : "用手机测量电脑音箱";
    byId("intro").textContent = "请先断开蓝牙耳机，暂停其他播放。测量时请保持本页在前台。";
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
  if (key !== lastChart) pointer = null;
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
  const left = 29, top = 10, right = width - 15, bottom = height - 26;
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
  if (idx !== null && Number.isFinite(curve.raw?.[idx])) {
    ctx.fillStyle = "#a4d9f477";
    ctx.fillRect(left, y(curve.raw[idx]), right - left, 1);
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
    if (idx !== null && Number.isFinite(curve[id][idx])) {
      ctx.fillStyle = color;
      ctx.beginPath();
      ctx.arc(x(hz[idx]), y(curve[id][idx]), 3, 0, 2 * Math.PI);
      ctx.fill();
    }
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
chart.onpointerleave = chart.onpointercancel = event => {
  if (event.pointerType !== "mouse") return;
  pointer = null;
  drawChart(true);
};
window.addEventListener("resize", () => {
  if (ready) {
    drawMeter();
    if (results) drawChart(true);
  }
});
connect();
