const $ = selector => document.querySelector(selector);
const tracks = [...document.querySelectorAll('[data-track]')];
const audio = new Audio();
const hint = $('#status').textContent;
let active;
function stop() {
  audio.pause();
  active = null;
  tracks.forEach(button => button.setAttribute('aria-pressed', 'false'));
  $('#status').textContent = hint;
}
audio.onended = stop;
tracks.forEach(button => button.onclick = async () => {
  const previous = active;
  stop();
  if (previous === button) return;
  active = button;
  button.setAttribute('aria-pressed', 'true');
  $('#status').textContent = '正在播放 ' + button.textContent;
  audio.src = 'assets/' + button.dataset.track + '.mp3';
  try {
    await audio.play();
  } catch {
    if (active === button) {
      stop();
      $('#status').textContent = '音频未能加载，请稍后再试。';
    }
  }
});
const modal = $('dialog');
$('#watch').onclick = () => {
  stop();
  modal.showModal();
  $('video').play().catch(() => {});
};
$('#close').onclick = () => modal.close();
modal.onclose = () => $('video').pause();
document.querySelectorAll('[data-img]').forEach(button => {
  button.onclick = () => {
    $('.steps [aria-pressed=true]').setAttribute('aria-pressed', 'false');
    button.setAttribute('aria-pressed', 'true');
    $('#shot').href = $('#shot img').src = 'assets/' + button.dataset.img + '.png';
    $('#shot img').alt = button.firstChild.textContent + '，打开查看大图';
  };
});

function chart({f, raw, est}) {
  const el = $('canvas');
  const ctx = el.getContext('2d');
  const selection = hz => Math.round(Math.log10(hz / 20) / 3 * (f.length - 1));
  let index = selection(110);
  function draw() {
    const w = el.clientWidth, h = el.clientHeight;
    const scale = window.devicePixelRatio || 1;
    el.width = Math.round(w * scale);
    el.height = Math.round(h * scale);
    ctx.scale(scale, scale);
    const x = i => 31 + (w - 48) * i / (f.length - 1);
    const y = db => 18 + (h - 48) * (15 - db) / 20;
    const line = (a,b,c,d,color) => {
      ctx.beginPath();
      ctx.strokeStyle = color;
      ctx.moveTo(a,b);
      ctx.lineTo(c,d);
      ctx.stroke();
    };
    ctx.font = '11px Consolas, monospace';
    ctx.fillStyle = '#93a9bf';
    ctx.textAlign = 'right';
    for (const db of [-5,0,5,10,15]) {
      ctx.fillText(db > 0 ? '+'+db : db, 25, y(db)+4);
      line(31,y(db),w-17,y(db),db ? '#253545' : '#4b6478');
    }
    ctx.textAlign = 'center';
    for (const hz of [20,100,1000,5000,20000]) {
      const px = x(selection(hz));
      line(px,18,px,h-30,'#253545');
      ctx.fillText(hz >= 1000 ? hz/1000+'k' : hz, px,h-9);
    }
    line(x(index),18,x(index),h-30,'#b6e9ff77');
    [raw,est].forEach((points,j) => {
      ctx.strokeStyle = ctx.fillStyle = j ? '#87baff' : '#65f6d5';
      ctx.lineWidth = 2;
      ctx.setLineDash(j ? [5,4] : []);
      ctx.beginPath();
      points.forEach((value,i) => ctx.lineTo(x(i),y(value)));
      ctx.stroke();
      ctx.beginPath();
      ctx.arc(x(index),y(points[index]),4,0,Math.PI*2);
      ctx.fill();
      const db = points[index];
      $('.legend').children[j].textContent = (j ? '校正预估 ' : '原声 ') + (db > 0 ? '+' : '') + db.toFixed(1) + ' dB';
    });
    $('#readout').textContent = Math.round(f[index]) + ' Hz';
  }
  el.onpointermove = el.onpointerdown = event => {
    const ratio = (event.clientX - el.getBoundingClientRect().left - 31) / (el.clientWidth - 48);
    index = Math.round(Math.max(0,Math.min(1,ratio)) * (f.length-1));
    draw();
  };
  el.onpointerleave = () => { index = selection(110); draw(); };
  new ResizeObserver(draw).observe(el);
  draw();
}
fetch('assets/response.json').then(response => response.json()).then(chart)
  .catch(() => { $('canvas').hidden = true; });
