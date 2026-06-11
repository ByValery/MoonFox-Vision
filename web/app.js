const api = {
  async request(path, options = {}) {
    const response = await fetch(path, {
      ...options,
      headers: { "Content-Type": "application/json", ...(options.headers || {}) }
    });
    const data = await response.json();
    if (!response.ok) {
      const error = new Error(data.error || "Ошибка запроса");
      error.code = data.code;
      throw error;
    }
    return data;
  },
  cameras: () => api.request("/api/cameras"),
  addCamera: camera => api.request("/api/cameras", { method: "POST", body: JSON.stringify(camera) }),
  validateCamera: camera => api.request("/api/cameras/validate", { method: "POST", body: JSON.stringify(camera) }),
  updateCamera: (id, patch) => api.request(`/api/cameras/${id}`, { method: "PATCH", body: JSON.stringify(patch) }),
  removeCamera: id => api.request(`/api/cameras/${id}`, { method: "DELETE" }),
  testCamera: id => api.request(`/api/cameras/${id}/test`, { method: "POST" }),
  discoverStream: id => api.request(`/api/cameras/${id}/discover`, { method: "POST" }),
  startStream: (id, force = false) => api.request(`/api/cameras/${id}/stream`, { method: "POST", body: JSON.stringify({ force }) }),
  recording: (id, active) => api.request(`/api/cameras/${id}/recording`, { method: "POST", body: JSON.stringify({ active }) }),
  recordingAll: active => api.request("/api/recordings/all", { method: "POST", body: JSON.stringify({ active }) }),
  recordings: () => api.request("/api/recordings"),
  storage: () => api.request("/api/storage/drives"),
  saveOrder: ids => api.request("/api/cameras/order", { method: "PUT", body: JSON.stringify({ ids }) }),
  network: () => api.request("/api/network"),
  scan: options => api.request("/api/scan", { method: "POST", body: JSON.stringify(options) }),
  settings: () => api.request("/api/settings"),
  saveSettings: settings => api.request("/api/settings", { method: "PUT", body: JSON.stringify(settings) })
};

const savedLayout = Number(localStorage.getItem("cameraHubLayout"));
const savedLayoutStyle = localStorage.getItem("cameraHubLayoutStyle");
const state = {
  cameras: [],
  statuses: {},
  streams: {},
  players: {},
  recordings: { activeIds: [], files: [], root: "" },
  audioCameraId: null,
  recoveringStreams: new Set(),
  streamRecoveryAttempts: {},
  editingCameraId: null,
  layout: [1, 2, 4, 6, 9, 12, 16].includes(savedLayout) ? savedLayout : 4,
  layoutStyle: ["uniform", "focus", "duo", "wide"].includes(savedLayoutStyle) ? savedLayoutStyle : "uniform"
};
const pages = {
  live: ["Прямой эфир", "Просмотр камер в реальном времени"],
  cameras: ["Камеры", "Подключение и управление источниками"],
  archive: ["Архив", "Записи с камер наблюдения"],
  settings: ["Настройки", "Хранилище и параметры системы"]
};

const escapeHtml = value => String(value ?? "").replace(/[&<>"']/g, char => ({
  "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#039;"
}[char]));

function cameraQualityLabel(camera) {
  const labels = {
    original: "Оригинал",
    fullhd: "Full HD",
    hd: "HD",
    balanced: "До 960×720",
    economy: "640×360"
  };
  return `${labels[camera.qualityPreset] || labels.balanced} · ${camera.streamFps || 15} FPS · ${camera.streamBitrateKbps || 1200} Кбит/с`;
}

function toast(message) {
  const node = document.querySelector("#toast");
  node.textContent = message;
  node.classList.add("show");
  setTimeout(() => node.classList.remove("show"), 2200);
}

function openCameraDialog(camera = null) {
  const form = document.querySelector("#camera-form");
  form.reset();
  state.editingCameraId = camera?.id || null;
  document.querySelector("#camera-dialog-title").textContent = camera ? "Редактирование камеры" : "Новая камера";
  document.querySelector("#camera-dialog-subtitle").textContent = camera ? "Измените параметры подключения" : "Добавьте сетевой источник видео";
  document.querySelector("#camera-submit-button").textContent = camera ? "Сохранить изменения" : "Добавить камеру";
  const validation = document.querySelector("#camera-validation");
  validation.className = "camera-validation hidden";
  validation.textContent = "";

  if (camera) {
    const defaults = {
      qualityPreset: "balanced",
      streamFps: 15,
      streamBitrateKbps: 1200
    };
    for (const key of ["name", "location", "protocol", "url", "username", "password", "webPort", "qualityPreset", "streamFps", "streamBitrateKbps"]) {
      if (form.elements[key]) form.elements[key].value = camera[key] ?? defaults[key] ?? "";
    }
  } else {
    form.elements.qualityPreset.value = "balanced";
    form.elements.streamFps.value = "15";
    form.elements.streamBitrateKbps.value = "1200";
  }
  form.elements.protocol.dispatchEvent(new Event("change"));
  document.querySelector("#camera-dialog").showModal();
}

function setCameraValidation(message, type = "checking") {
  const node = document.querySelector("#camera-validation");
  node.className = `camera-validation ${type}`;
  node.textContent = message;
}

async function validateCameraForm() {
  const form = document.querySelector("#camera-form");
  const camera = Object.fromEntries(new FormData(form));
  if (state.editingCameraId) camera.id = state.editingCameraId;
  if (!camera.url) {
    setCameraValidation("Укажите адрес камеры.", "error");
    throw new Error("Укажите адрес камеры");
  }
  setCameraValidation("Проверяем подключение, логин и пароль...", "checking");
  try {
    const result = await api.validateCamera(camera);
    if (result.url && form.elements.url) form.elements.url.value = result.url;
    const details = result.width && result.height ? ` Поток: ${result.codec.toUpperCase()}, ${result.width}×${result.height}.` : "";
    setCameraValidation(`${result.message}${details}`, "success");
    return { ...camera, url: result.url || camera.url };
  } catch (error) {
    const messages = {
      address_required: "Укажите адрес камеры.",
      camera_auth_failed: "Камера не подтвердила подключение. Проверьте логин, пароль, IP-адрес, RTSP-порт и путь потока.",
      camera_validation_error: "Не удалось проверить камеру. Проверьте её доступность и параметры подключения."
    };
    const message = messages[error.code] || error.message;
    setCameraValidation(message, "error");
    throw new Error(message);
  }
}

function streamContent(camera) {
  const url = escapeHtml(camera.url);
  const status = state.statuses[camera.id];
  const stream = state.streams[camera.id];
  if (stream?.playlist) {
    const muted = state.audioCameraId === camera.id ? "" : "muted";
    return `<video class="live-video" data-camera-id="${camera.id}" data-hls-url="${escapeHtml(stream.playlist)}" controls ${muted} autoplay playsinline></video>`;
  }
  if (stream?.loading) {
    return `<div class="camera-placeholder"><div><span class="spinner"></span><strong>${escapeHtml(stream.message || "Подключаем видео...")}</strong><p>Поиск потока и первый запуск могут занять до минуты.</p></div></div>`;
  }
  if (stream?.error) {
    return `<div class="camera-placeholder offline"><div><span>!</span><strong>Видео не запущено</strong><p>${escapeHtml(stream.error)}</p><button class="secondary" data-find-stream="${camera.id}">Найти поток снова</button></div></div>`;
  }
  if (status && !status.online) {
    return `<div class="camera-placeholder offline"><div><span>!</span><strong>Камера недоступна</strong><p>Устройство ${escapeHtml(status.host || "")}:${escapeHtml(status.port || "")} не отвечает. Проверьте питание, IP-адрес и подключение к сети.</p><button class="secondary" data-test-camera="${camera.id}">Проверить снова</button></div></div>`;
  }
  if (camera.protocol === "mjpeg") return `<img src="${url}" alt="${escapeHtml(camera.name)}">`;
  if (camera.protocol === "hls" && /\.m3u8($|\?)/i.test(camera.url)) {
    return `<video src="${url}" controls muted autoplay playsinline></video>`;
  }
  return `<div class="camera-placeholder"><div><span>◉</span><p>${camera.protocol.toUpperCase()}-порт отвечает. Можно автоматически найти и запустить видеопоток.</p><button class="secondary" data-find-stream="${camera.id}">Найти и показать видео</button></div></div>`;
}

function render() {
  Object.values(state.players).forEach(player => {
    try { player.destroy(); } catch {}
  });
  state.players = {};
  const grid = document.querySelector("#camera-grid");
  const emptyLive = document.querySelector("#empty-live");
  applyGridLayout();
  grid.innerHTML = state.cameras.map(camera => `
    <article class="camera-card" draggable="true" data-camera-id="${camera.id}">
      ${streamContent(camera)}
      <div class="camera-overlay">
        <div><strong>${escapeHtml(camera.name)}</strong><small>${escapeHtml(camera.location || camera.url)}</small></div>
        <div class="camera-card-actions">
          <button class="audio-button ${state.audioCameraId === camera.id ? "active" : ""}" data-audio="${camera.id}" title="${state.audioCameraId === camera.id ? "Выключить звук" : "Слушать звук камеры"}">${state.audioCameraId === camera.id ? "Звук включён" : "Звук"}</button>
          <button class="record-button ${state.recordings.activeIds.includes(camera.id) ? "active" : ""}" data-record="${camera.id}" title="${state.recordings.activeIds.includes(camera.id) ? "Остановить запись" : "Начать запись"}">${state.recordings.activeIds.includes(camera.id) ? "■ REC" : "● REC"}</button>
          <button class="card-fullscreen-button" data-fullscreen="${camera.id}" title="Развернуть камеру на весь экран">⛶</button>
          <button class="card-delete-button" data-delete="${camera.id}" title="Удалить камеру">×</button>
          <span class="badge">${escapeHtml(camera.protocol)}</span>
        </div>
      </div>
    </article>`).join("");
  emptyLive.classList.toggle("hidden", state.cameras.length > 0);

  const list = document.querySelector("#camera-list");
  list.innerHTML = state.cameras.length ? state.cameras.map(camera => `
    <div class="camera-row" draggable="true" data-camera-id="${camera.id}">
      <span class="drag-handle" title="Перетащить">⋮⋮</span>
      <div class="camera-details">
        <div class="camera-symbol">◉</div>
        <div><strong>${escapeHtml(camera.name)}</strong><small>${escapeHtml(camera.protocol.toUpperCase())} · ${escapeHtml(camera.location || "Без расположения")} · ${escapeHtml(cameraQualityLabel(camera))} · ${escapeHtml(camera.url)}</small></div>
      </div>
      <div class="row-actions">
        <button class="secondary move-button" data-move-up="${camera.id}" title="Переместить вверх">↑</button>
        <button class="secondary move-button" data-move-down="${camera.id}" title="Переместить вниз">↓</button>
        <button class="secondary" data-edit="${camera.id}">Изменить</button>
        <button class="danger" data-delete="${camera.id}">Удалить</button>
      </div>
    </div>`).join("") : `<div class="empty-state"><p>Подключенных камер пока нет.</p><button class="primary" data-open-camera>Добавить камеру</button></div>`;
  attachVideoPlayers();
  renderArchive();
}

function applyGridLayout() {
  const grid = document.querySelector("#camera-grid");
  if (!grid) return;
  grid.className = `camera-grid layout-${state.layout} mode-${state.layoutStyle}`;
  document.querySelectorAll("[data-layout]").forEach(button => {
    button.classList.toggle("active", Number(button.dataset.layout) === state.layout);
  });
  document.querySelectorAll("[data-layout-style]").forEach(button => {
    button.classList.toggle("active", button.dataset.layoutStyle === state.layoutStyle);
  });
}

async function setMonitorMode(active) {
  document.body.classList.toggle("monitor-mode", active);
  if (active) {
    try {
      if (!document.fullscreenElement) await document.documentElement.requestFullscreen();
    } catch {}
  } else if (document.fullscreenElement) {
    try { await document.exitFullscreen(); } catch {}
  }
}

function renderCameraMedia(camera) {
  const card = document.querySelector(`.camera-card[data-camera-id="${CSS.escape(camera.id)}"]`);
  if (!card) return;
  if (state.players[camera.id]) {
    try { state.players[camera.id].destroy(); } catch {}
    delete state.players[camera.id];
  }
  const template = document.createElement("template");
  template.innerHTML = streamContent(camera).trim();
  const media = template.content.firstElementChild;
  if (!media) return;
  card.firstElementChild.replaceWith(media);
  attachVideoPlayers(card);
}

function formatBytes(bytes) {
  if (!bytes) return "0 Б";
  const units = ["Б", "КБ", "МБ", "ГБ"];
  const index = Math.min(Math.floor(Math.log(bytes) / Math.log(1024)), units.length - 1);
  return `${(bytes / (1024 ** index)).toFixed(index > 1 ? 1 : 0)} ${units[index]}`;
}

function renderArchive() {
  const root = document.querySelector("#archive-root");
  const list = document.querySelector("#archive-list");
  if (!root || !list) return;
  root.textContent = state.recordings.root ? `Папка: ${state.recordings.root}` : "Папка хранения не определена";
  if (!document.querySelector("#page-archive").classList.contains("active")) return;
  list.innerHTML = state.recordings.files.length ? state.recordings.files.map(file => `
    <article class="archive-item">
      <div class="archive-preview">
        ${file.active ? `<div class="recording-now"><i></i> Идёт запись</div>` : `<video controls preload="metadata" src="${escapeHtml(file.url)}"></video>`}
      </div>
      <div class="archive-info">
        <strong>${escapeHtml(file.cameraName)}</strong>
        <span>${new Date(file.createdAt).toLocaleString("ru-RU")} · ${formatBytes(file.size)}</span>
        <small>${escapeHtml(file.fileName)}</small>
      </div>
      <a class="secondary archive-download" href="${escapeHtml(file.url)}" download>Скачать</a>
    </article>`).join("") : `
      <div class="empty-state archive-empty">
        <div class="empty-icon">▣</div><h2>Записей пока нет</h2>
        <p>Нажмите REC у нужной камеры или «Записать все» на странице прямого эфира.</p>
      </div>`;
}

async function refreshRecordings(renderPage = true) {
  state.recordings = await api.recordings();
  state.cameras.forEach(camera => {
    camera.recording = state.recordings.activeIds.includes(camera.id);
  });
  if (renderPage) {
    updateRecordingButtons();
    renderArchive();
  }
}

function updateRecordingButtons() {
  document.querySelectorAll("[data-record]").forEach(button => {
    const active = state.recordings.activeIds.includes(button.dataset.record);
    button.classList.toggle("active", active);
    button.title = active ? "Остановить запись" : "Начать запись";
    button.textContent = active ? "■ REC" : "● REC";
  });
}

function updateAudioButtons() {
  document.querySelectorAll("[data-audio]").forEach(button => {
    const active = button.dataset.audio === state.audioCameraId;
    button.classList.toggle("active", active);
    button.title = active ? "Выключить звук" : "Слушать звук камеры";
    button.textContent = active ? "Звук включён" : "Звук";
  });
}

async function recoverCameraStream(cameraId, player, video) {
  if (state.recoveringStreams.has(cameraId) || !document.body.contains(video)) return;
  state.recoveringStreams.add(cameraId);
  const attempts = (state.streamRecoveryAttempts[cameraId] || 0) + 1;
  state.streamRecoveryAttempts[cameraId] = attempts;
  try {
    const started = await api.startStream(cameraId, true);
    if (!document.body.contains(video)) return;
    player.stopLoad();
    player.loadSource(`${started.playlist}?t=${Date.now()}`);
    player.startLoad(-1);
    video.play().catch(() => {});
  } catch (error) {
    if (attempts >= 3) {
      state.streams[cameraId] = {
        error: `Поток камеры несколько раз остановился: ${error.message}`
      };
      const camera = state.cameras.find(item => item.id === cameraId);
      if (camera) renderCameraMedia(camera);
    }
  } finally {
    state.recoveringStreams.delete(cameraId);
  }
}

function attachVideoPlayers(root = document) {
  root.querySelectorAll("video[data-hls-url]").forEach((video, index) => {
    const source = `${video.dataset.hlsUrl}?t=${Date.now()}`;
    const cameraId = video.dataset.cameraId;
    video.muted = state.audioCameraId !== cameraId;
    if (window.Hls?.isSupported()) {
      let playbackStarted = false;
      let stallTimer = null;
      const playbackTimeout = setTimeout(() => {
        if (playbackStarted || !document.body.contains(video)) return;
        player.destroy();
        state.streams[cameraId] = {
          error: "Видео не начало воспроизводиться за 20 секунд. Нажмите «Найти поток снова»."
        };
        const camera = state.cameras.find(item => item.id === cameraId);
        if (camera) renderCameraMedia(camera);
      }, 20000);
      const player = new Hls({
        liveSyncDurationCount: 3,
        liveMaxLatencyDurationCount: 6,
        maxBufferLength: 8,
        maxMaxBufferLength: 12,
        backBufferLength: 2,
        manifestLoadingMaxRetry: 8,
        levelLoadingMaxRetry: 8,
        fragLoadingMaxRetry: 12,
        fragLoadingRetryDelay: 500,
        startFragPrefetch: true
      });
      let networkRecoveries = 0;
      let mediaRecoveries = 0;
      setTimeout(() => {
        if (!document.body.contains(video)) return;
        player.loadSource(source);
        player.attachMedia(video);
      }, index * 700);
      player.on(Hls.Events.MANIFEST_PARSED, () => {
        networkRecoveries = 0;
        video.play().catch(() => {});
      });
      player.on(Hls.Events.FRAG_BUFFERED, () => {
        if (video.paused) video.play().catch(() => {});
      });
      video.addEventListener("playing", () => {
        playbackStarted = true;
        state.streamRecoveryAttempts[cameraId] = 0;
        clearTimeout(stallTimer);
        clearTimeout(playbackTimeout);
      });
      const scheduleRecovery = () => {
        clearTimeout(stallTimer);
        const stalledAt = video.currentTime;
        stallTimer = setTimeout(() => {
          if (!document.body.contains(video) || video.currentTime > stalledAt + 0.5) return;
          if (video.buffered.length) {
            const end = video.buffered.end(video.buffered.length - 1);
            video.currentTime = Math.max(0, end - 0.5);
          }
          player.startLoad(-1);
          const softRecoveryAt = video.currentTime;
          stallTimer = setTimeout(() => {
            if (!document.body.contains(video) || video.currentTime > softRecoveryAt + 0.5) return;
            recoverCameraStream(cameraId, player, video);
          }, 10000);
        }, 12000);
      };
      video.addEventListener("waiting", scheduleRecovery);
      video.addEventListener("stalled", scheduleRecovery);
      player.on(Hls.Events.ERROR, (_event, data) => {
        if (!data.fatal) return;
        if (data.type === Hls.ErrorTypes.NETWORK_ERROR && networkRecoveries < 4) {
          networkRecoveries += 1;
          setTimeout(() => player.startLoad(-1), 750 * networkRecoveries);
          return;
        }
        if (data.type === Hls.ErrorTypes.MEDIA_ERROR && mediaRecoveries < 2) {
          mediaRecoveries += 1;
          player.recoverMediaError();
          return;
        }
        if ((state.streamRecoveryAttempts[cameraId] || 0) < 3) {
          recoverCameraStream(cameraId, player, video);
          return;
        }
        clearTimeout(playbackTimeout);
        clearTimeout(stallTimer);
        player.destroy();
        state.streams[cameraId] = {
          error: `Ошибка воспроизведения HLS: ${data.details || "неизвестная ошибка"}. Нажмите «Найти поток снова».`
        };
        const camera = state.cameras.find(item => item.id === cameraId);
        if (camera) renderCameraMedia(camera);
      });
      video.addEventListener("waiting", () => {
        if (video.buffered.length) {
          const end = video.buffered.end(video.buffered.length - 1);
          if (end - video.currentTime > 4) video.currentTime = Math.max(0, end - 0.75);
        }
      });
      state.players[cameraId] = player;
    } else if (video.canPlayType("application/vnd.apple.mpegurl")) {
      video.src = source;
      video.play().catch(() => {});
    }
  });
}

async function prepareCameraStream(camera, forceDiscovery = false, renderChanges = true) {
  if (camera.protocol !== "rtsp") return;
  state.streams[camera.id] = { loading: true, message: "Ищем RTSP-поток..." };
  if (renderChanges) renderCameraMedia(camera);
  try {
    const uri = new URL(camera.url);
    let streamDiscovered = false;
    if (forceDiscovery || !uri.pathname || uri.pathname === "/") {
      const found = await api.discoverStream(camera.id);
      camera.url = found.url;
      streamDiscovered = true;
      state.streams[camera.id] = { loading: true, message: `Поток найден: ${found.width}×${found.height}. Запускаем видео...` };
      if (renderChanges) renderCameraMedia(camera);
    } else {
      state.streams[camera.id] = { loading: true, message: "Запускаем видеопоток..." };
      if (renderChanges) renderCameraMedia(camera);
    }
    let started;
    try {
      started = await api.startStream(camera.id);
    } catch (startError) {
      if (streamDiscovered) throw startError;
      state.streams[camera.id] = { loading: true, message: "Сохранённый адрес не ответил. Ищем рабочий поток..." };
      if (renderChanges) renderCameraMedia(camera);
      const found = await api.discoverStream(camera.id);
      camera.url = found.url;
      state.streams[camera.id] = { loading: true, message: `Поток найден: ${found.width}×${found.height}. Запускаем видео...` };
      if (renderChanges) renderCameraMedia(camera);
      started = await api.startStream(camera.id);
    }
    state.streams[camera.id] = { playlist: started.playlist };
    if (renderChanges) renderCameraMedia(camera);
  } catch (error) {
    state.streams[camera.id] = { error: error.message };
    if (renderChanges) renderCameraMedia(camera);
  }
}

async function saveOrder() {
  await api.saveOrder(state.cameras.map(camera => camera.id));
}

async function moveCamera(id, offset) {
  const index = state.cameras.findIndex(camera => camera.id === id);
  const target = index + offset;
  if (index < 0 || target < 0 || target >= state.cameras.length) return;
  [state.cameras[index], state.cameras[target]] = [state.cameras[target], state.cameras[index]];
  render();
  await saveOrder();
}

async function load() {
  try {
    const cameras = await api.cameras();
    state.cameras = Array.isArray(cameras) ? cameras : [];
    try { await refreshRecordings(false); } catch {}
    const rtspCameras = state.cameras.filter(camera => camera.protocol === "rtsp" && camera.enabled !== false);
    rtspCameras.forEach(camera => {
      state.streams[camera.id] = { loading: true, message: "Автоматически запускаем видеопоток..." };
    });
    render();
    const statusChecks = Promise.all(state.cameras.map(async camera => {
      try { state.statuses[camera.id] = await api.testCamera(camera.id); } catch {}
    }));
    await Promise.all(rtspCameras.map(camera => prepareCameraStream(camera)));
    await statusChecks;
    const settings = await api.settings();
    Object.entries(settings).forEach(([key, value]) => {
      const field = document.querySelector(`#settings-form [name="${key}"]`);
      if (field) field.value = value;
    });
    try {
      const storage = await api.storage();
      document.querySelector("#recording-path-options").innerHTML = storage.drives.map(drive =>
        `<option value="${escapeHtml(drive.suggestedPath)}">${escapeHtml(drive.name)} · свободно ${formatBytes(drive.freeBytes)}</option>`
      ).join("");
    } catch {}
  } catch (error) {
    toast(error.message);
  }
}

document.addEventListener("click", async event => {
  const nav = event.target.closest("[data-page]");
  if (nav) {
    document.querySelectorAll(".nav-item").forEach(item => item.classList.remove("active"));
    nav.classList.add("active");
    document.querySelectorAll(".page").forEach(page => page.classList.remove("active"));
    document.querySelector(`#page-${nav.dataset.page}`).classList.add("active");
    document.querySelector("#page-title").textContent = pages[nav.dataset.page][0];
    document.querySelector("#page-subtitle").textContent = pages[nav.dataset.page][1];
    document.querySelector("#layout-switcher").style.display = nav.dataset.page === "live" ? "" : "none";
    document.querySelector("#layout-style-switcher").style.display = nav.dataset.page === "live" ? "" : "none";
    document.querySelector("[data-monitor-enter]").classList.toggle("hidden", nav.dataset.page !== "live");
    document.querySelector("#recording-actions").classList.toggle("hidden", nav.dataset.page !== "live");
    document.querySelector("#camera-actions").classList.toggle("hidden", nav.dataset.page !== "cameras");
    if (nav.dataset.page !== "archive") {
      document.querySelectorAll("#archive-list video").forEach(video => {
        video.pause();
        video.removeAttribute("src");
        video.load();
      });
    }
    if (nav.dataset.page === "archive") {
      try { await refreshRecordings(); } catch (error) { toast(error.message); }
    }
  }

  if (event.target.closest("[data-open-camera]")) openCameraDialog();
  if (event.target.closest("[data-close]")) {
    state.editingCameraId = null;
    document.querySelector("#camera-dialog").close();
  }
  if (event.target.closest("[data-open-scanner]")) {
    const dialog = document.querySelector("#scanner-dialog");
    dialog.showModal();
    try {
      const network = await api.network();
      if (network.subnets?.length) dialog.querySelector("[name=subnet]").value = network.subnets[0];
    } catch {}
  }
  if (event.target.closest("[data-close-scanner]")) document.querySelector("#scanner-dialog").close();
  if (event.target.closest("[data-validate-camera]")) {
    const button = event.target.closest("[data-validate-camera]");
    button.disabled = true;
    try {
      await validateCameraForm();
    } catch {} finally {
      button.disabled = false;
    }
  }

  const foundCamera = event.target.closest("[data-use-device]");
  if (foundCamera) {
    const device = JSON.parse(decodeURIComponent(foundCamera.dataset.useDevice));
    const form = document.querySelector("#camera-form");
    form.elements.name.value = `Камера ${device.ip}`;
    form.elements.location.value = "";
    form.elements.protocol.value = device.protocol;
    form.elements.url.value = device.suggestedUrl;
    document.querySelector("#scanner-dialog").close();
    state.editingCameraId = null;
    document.querySelector("#camera-dialog-title").textContent = "Новая камера";
    document.querySelector("#camera-dialog-subtitle").textContent = "Проверьте найденные параметры подключения";
    document.querySelector("#camera-submit-button").textContent = "Добавить камеру";
    form.elements.protocol.dispatchEvent(new Event("change"));
    document.querySelector("#camera-dialog").showModal();
  }

  const layout = event.target.closest("[data-layout]");
  if (layout) {
    state.layout = Number(layout.dataset.layout);
    localStorage.setItem("cameraHubLayout", String(state.layout));
    applyGridLayout();
  }

  const layoutStyle = event.target.closest("[data-layout-style]");
  if (layoutStyle) {
    state.layoutStyle = layoutStyle.dataset.layoutStyle;
    localStorage.setItem("cameraHubLayoutStyle", state.layoutStyle);
    applyGridLayout();
  }

  if (event.target.closest("[data-monitor-enter]")) await setMonitorMode(true);
  if (event.target.closest("[data-monitor-exit]")) await setMonitorMode(false);

  const remove = event.target.closest("[data-delete]");
  if (remove && confirm("Удалить эту камеру?")) {
    await api.removeCamera(remove.dataset.delete);
    state.cameras = state.cameras.filter(camera => camera.id !== remove.dataset.delete);
    render();
    toast("Камера удалена");
  }

  const edit = event.target.closest("[data-edit]");
  if (edit) {
    const camera = state.cameras.find(item => item.id === edit.dataset.edit);
    if (camera) openCameraDialog(camera);
  }

  const moveUp = event.target.closest("[data-move-up]");
  if (moveUp) await moveCamera(moveUp.dataset.moveUp, -1);
  const moveDown = event.target.closest("[data-move-down]");
  if (moveDown) await moveCamera(moveDown.dataset.moveDown, 1);

  const fullscreen = event.target.closest("[data-fullscreen]");
  if (fullscreen) {
    const card = fullscreen.closest(".camera-card");
    try {
      if (document.fullscreenElement) {
        await document.exitFullscreen();
      } else if (card?.requestFullscreen) {
        await card.requestFullscreen();
      }
    } catch {
      toast("Браузер не разрешил полноэкранный режим");
    }
  }

  const audio = event.target.closest("[data-audio]");
  if (audio) {
    const cameraId = audio.dataset.audio;
    const video = document.querySelector(`video[data-camera-id="${CSS.escape(cameraId)}"]`);
    if (!video) {
      toast("Видеопоток камеры ещё не готов");
      return;
    }
    const enable = state.audioCameraId !== cameraId || video.muted;
    document.querySelectorAll("video[data-camera-id]").forEach(item => {
      item.muted = true;
    });
    state.audioCameraId = enable ? cameraId : null;
    if (enable) {
      video.muted = false;
      video.volume = 1;
      video.play().catch(() => {});
    }
    updateAudioButtons();
  }

  const record = event.target.closest("[data-record]");
  if (record) {
    const camera = state.cameras.find(item => item.id === record.dataset.record);
    if (!camera) return;
    const active = !state.recordings.activeIds.includes(camera.id);
    try {
      await api.recording(camera.id, active);
      await refreshRecordings();
      toast(active ? `Запись «${camera.name}» начата` : `Запись «${camera.name}» остановлена`);
    } catch (error) {
      toast(error.message);
    }
  }

  const recordAll = event.target.closest("[data-record-all]");
  if (recordAll) {
    const active = recordAll.dataset.recordAll === "true";
    recordAll.disabled = true;
    try {
      const response = await api.recordingAll(active);
      await refreshRecordings();
      const failed = response.results.filter(item => item.error).length;
      toast(active ? `Запись камер запущена${failed ? `. Ошибок: ${failed}` : ""}` : "Все записи остановлены");
    } catch (error) {
      toast(error.message);
    } finally {
      recordAll.disabled = false;
    }
  }

  if (event.target.closest("[data-refresh-archive]")) {
    try { await refreshRecordings(); } catch (error) { toast(error.message); }
  }

  const testCamera = event.target.closest("[data-test-camera]");
  if (testCamera) {
    testCamera.disabled = true;
    testCamera.textContent = "Проверяем...";
    try {
      state.statuses[testCamera.dataset.testCamera] = await api.testCamera(testCamera.dataset.testCamera);
      render();
      toast(state.statuses[testCamera.dataset.testCamera].online ? "Камера отвечает" : "Камера недоступна");
    } catch (error) {
      toast(error.message);
    }
  }

  const findStream = event.target.closest("[data-find-stream]");
  if (findStream) {
    const camera = state.cameras.find(item => item.id === findStream.dataset.findStream);
    if (camera) prepareCameraStream(camera, true);
  }
});

let draggedCameraId = null;
document.addEventListener("dragstart", event => {
  const camera = event.target.closest("[data-camera-id]");
  if (!camera) return;
  draggedCameraId = camera.dataset.cameraId;
  camera.classList.add("dragging");
  event.dataTransfer.effectAllowed = "move";
});
document.addEventListener("dragover", event => {
  const camera = event.target.closest("[data-camera-id]");
  if (!camera || camera.dataset.cameraId === draggedCameraId) return;
  event.preventDefault();
  document.querySelectorAll(".drag-target").forEach(node => node.classList.remove("drag-target"));
  camera.classList.add("drag-target");
});
document.addEventListener("drop", async event => {
  const target = event.target.closest("[data-camera-id]");
  if (!target || !draggedCameraId || target.dataset.cameraId === draggedCameraId) return;
  event.preventDefault();
  const from = state.cameras.findIndex(camera => camera.id === draggedCameraId);
  const to = state.cameras.findIndex(camera => camera.id === target.dataset.cameraId);
  const [camera] = state.cameras.splice(from, 1);
  state.cameras.splice(to, 0, camera);
  render();
  await saveOrder();
  toast("Порядок камер сохранен");
});
document.addEventListener("dragend", () => {
  draggedCameraId = null;
  document.querySelectorAll(".dragging, .drag-target").forEach(node => node.classList.remove("dragging", "drag-target"));
});

document.querySelector("#scanner-form").addEventListener("submit", async event => {
  event.preventDefault();
  const form = event.currentTarget;
  const button = document.querySelector("#scan-button");
  const results = document.querySelector("#scan-results");
  const values = Object.fromEntries(new FormData(form));
  values.start = Number(values.start);
  values.end = Number(values.end);
  button.disabled = true;
  button.textContent = "Идет поиск...";
  results.innerHTML = `<div class="scan-status">Проверяем локальную сеть. Не закрывайте это окно.</div>`;
  try {
    const response = await api.scan(values);
    results.innerHTML = response.devices.length ? response.devices.map(device => `
      <div class="scan-result">
        <div><strong>${escapeHtml(device.ip)}</strong><small>Подтверждённая камера · RTSP-порт: ${device.ports.join(", ")}</small></div>
        <button type="button" class="secondary" data-use-device="${encodeURIComponent(JSON.stringify(device))}">Добавить</button>
      </div>`).join("") : `<div class="scan-status">Камеры на проверенных портах не найдены.</div>`;
  } catch (error) {
    results.innerHTML = `<div class="scan-status">${escapeHtml(error.message)}</div>`;
  } finally {
    button.disabled = false;
    button.textContent = "Начать поиск";
  }
});

document.querySelector("#camera-form").addEventListener("submit", async event => {
  event.preventDefault();
  const form = event.currentTarget;
  const submit = document.querySelector("#camera-submit-button");
  submit.disabled = true;
  let cameraToRestart = null;
  try {
    const camera = await validateCameraForm();
    if (state.editingCameraId) {
      const updated = await api.updateCamera(state.editingCameraId, camera);
      const index = state.cameras.findIndex(item => item.id === state.editingCameraId);
      if (index >= 0) state.cameras[index] = updated;
      delete state.streams[state.editingCameraId];
      delete state.statuses[state.editingCameraId];
      try { state.statuses[state.editingCameraId] = await api.testCamera(state.editingCameraId); } catch {}
      if (updated.protocol === "rtsp" && updated.enabled !== false) {
        cameraToRestart = updated;
      }
      toast("Изменения сохранены");
    } else {
      const added = await api.addCamera(camera);
      state.cameras.push(added);
      if (added.protocol === "rtsp" && added.enabled !== false) {
        cameraToRestart = added;
      }
      toast("Камера добавлена");
    }
    state.editingCameraId = null;
    render();
    form.reset();
    document.querySelector("#camera-dialog").close();
    if (cameraToRestart) prepareCameraStream(cameraToRestart);
  } catch (error) {
    toast(error.message);
  } finally {
    submit.disabled = false;
  }
});

document.querySelector("#settings-form").addEventListener("submit", async event => {
  event.preventDefault();
  const values = Object.fromEntries(new FormData(event.currentTarget));
  ["maxStorageGb", "retentionDays", "segmentMinutes", "serverPort"].forEach(key => values[key] = Number(values[key]));
  try {
    const saved = await api.saveSettings(values);
    await refreshRecordings(false);
    renderArchive();
    const restartMessage = saved.restartRequired ? ` Новый адрес после перезапуска: http://localhost:${saved.serverPort}` : "";
    toast(`Настройки сохранены.${restartMessage}`);
  } catch (error) {
    toast(error.message);
  }
});

document.querySelector("[name=protocol]").addEventListener("change", event => {
  const help = {
    rtsp: "RTSP обычно использует порт 554. Веб-порт камеры (например 89) указывается отдельно.",
    hls: "HLS (.m3u8) может воспроизводиться браузером, если формат и CORS разрешены камерой.",
    mjpeg: "HTTP/MJPEG можно показывать напрямую, если камера разрешает доступ из браузера.",
    onvif: "ONVIF используется для обнаружения и настройки; видео обычно передается по RTSP."
  };
  document.querySelector("#protocol-help").textContent = help[event.target.value];
});

document.querySelector("[name=qualityPreset]").addEventListener("change", event => {
  const defaults = {
    original: 4000,
    fullhd: 2500,
    hd: 1600,
    balanced: 1200,
    economy: 600
  };
  document.querySelector("[name=streamBitrateKbps]").value = defaults[event.target.value];
});

document.querySelectorAll("[data-layout]").forEach(button => {
  button.classList.toggle("active", Number(button.dataset.layout) === state.layout);
});
document.addEventListener("fullscreenchange", () => {
  if (!document.fullscreenElement) document.body.classList.remove("monitor-mode");
});
applyGridLayout();
load();
