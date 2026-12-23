"use strict";

const $ = (id) => document.getElementById(id);
const coarse = matchMedia("(pointer: coarse)").matches;

const storage = {
  get(key) { try { return localStorage.getItem(key); } catch { return null; } },
  set(key, value) { try { localStorage.setItem(key, value); } catch { /* storage is off */ } }
};

let socket = null;        // the open or opening WebSocket
let backend = "";         // its origin; empty after Disconnect
let retry = null;         // timer of the next attempt
let failures = 0;
let everOpened = false;   // whether this backend has accepted a connection
let sessions = [];
let current = null;       // the attached session
let windows = [];         // its tmux windows
let wanted = null;        // the session to return to after a reconnect
let switching = false;    // an attach is on its way, so "detached" is about the old session
let ctrl = false;         // the on-screen Ctrl key is held

/* ---------- Theme ---------- */

function setTheme(dark) {
  document.documentElement.dataset.theme = dark ? "dark" : "light";
  document.querySelector("meta[name=theme-color]").content = dark ? "#0a0d0d" : "#ffffff";
}
const savedTheme = storage.get("theme");
setTheme(savedTheme ? savedTheme === "dark" : matchMedia("(prefers-color-scheme: dark)").matches);
$("theme").addEventListener("click", () => {
  const dark = document.documentElement.dataset.theme !== "dark";
  setTheme(dark);
  storage.set("theme", dark ? "dark" : "light");
});

/* ---------- Terminal ---------- */

const terminal = new Terminal({
  cursorBlink: true,
  fontSize: coarse ? 13 : 14,
  lineHeight: 1.15,
  fontFamily: getComputedStyle(document.documentElement).getPropertyValue("--mono"),
  macOptionClickForcesSelection: true,
  scrollback: 0,          // tmux keeps the history
  theme: {
    background: "#0f1313", foreground: "#d7dbdb", cursor: "#4ade80", cursorAccent: "#0f1313", selectionBackground: "#2f4a3b",
    black: "#1c2121", red: "#f87171", green: "#4ade80", yellow: "#facc15", blue: "#79b8ff", magenta: "#d2a8ff", cyan: "#67e8f9", white: "#d7dbdb",
    brightBlack: "#7a8282", brightRed: "#fca5a5", brightGreen: "#86efac", brightYellow: "#fde047", brightBlue: "#a5d6ff", brightMagenta: "#e2c5ff", brightCyan: "#a5f3fc", brightWhite: "#ffffff"
  }
});
const fitter = new FitAddon.FitAddon();
terminal.loadAddon(fitter);
terminal.open($("terminal"));

// Measured with the terminal on screen, as a hidden one has no size.
function size() {
  document.body.dataset.view = "terminal";
  fitter.fit();
  return { cols: Math.max(terminal.cols, 2), rows: Math.max(terminal.rows, 2) };
}

const encoder = new TextEncoder();
function type(text) {
  if (ctrl && text.length === 1) {
    const code = text.toUpperCase().charCodeAt(0);
    if (code >= 64 && code < 96) text = String.fromCharCode(code - 64);
    holdCtrl(false);
  }
  if (current && socket?.readyState === WebSocket.OPEN) socket.send(encoder.encode(text));
}
terminal.onData(type);
terminal.onBinary((data) => {
  if (current && socket?.readyState === WebSocket.OPEN) socket.send(Uint8Array.from(data, (c) => c.charCodeAt(0)));
});
terminal.onResize(({ cols, rows }) => { if (current) send({ type: "resize", cols, rows }); });
new ResizeObserver(() => { if (document.body.dataset.view === "terminal") fitter.fit(); }).observe($("terminal"));

function holdCtrl(on) {
  ctrl = on;
  document.querySelector("[data-key=ctrl]").setAttribute("aria-pressed", String(on));
}
$("keys").addEventListener("pointerdown", (event) => event.preventDefault()); // keeps the phone keyboard open
$("keys").addEventListener("click", (event) => {
  const key = event.target.dataset.key;
  const arrow = { up: "A", down: "B", right: "C", left: "D" }[key];
  if (key === "ctrl") holdCtrl(!ctrl);
  else if (key === "esc") type("\x1b");
  else if (key === "tab") type("\t");
  else if (key === "prefix") type("\x02");
  else if (arrow) type((terminal.modes.applicationCursorKeysMode ? "\x1bO" : "\x1b[") + arrow);
});

/* ---------- Connection ---------- */

const isOpen = () => socket?.readyState === WebSocket.OPEN;
function send(message) { if (isOpen()) socket.send(JSON.stringify(message)); }

function connect(origin) {
  disconnect();
  backend = origin;
  failures = 0;
  everOpened = false;
  open();
}

function open() {
  clearTimeout(retry);
  const opening = new WebSocket(backend.replace(/^http/, "ws") + "/ws");
  socket = opening;
  opening.binaryType = "arraybuffer";
  opening.addEventListener("open", () => {
    if (socket !== opening) return;
    failures = 0;
    everOpened = true;
    storage.set("backend", backend);
    render();
    if (wanted) attach(wanted);
    else show("picker");
  });
  opening.addEventListener("message", (event) => {
    if (socket !== opening) return;
    if (typeof event.data === "string") receive(JSON.parse(event.data));
    else if (current) {
      terminal.write(new Uint8Array(event.data));
      refreshWindows();
    }
  });
  opening.addEventListener("close", () => {
    if (socket !== opening) return;
    socket = null;
    current = null;
    switching = false;
    failures += 1;
    retry = setTimeout(open, Math.min(1000 * 2 ** (failures - 1), 15000));
    if (!everOpened) show("welcome");
    render();
  });
  render();
}

function disconnect() {
  clearTimeout(retry);
  const old = socket;
  socket = null;
  backend = "";
  current = wanted = null;
  switching = false;
  sessions = [];
  old?.close();
  show("welcome");
  render();
}

function receive(message) {
  if (message.type === "sessions") {
    sessions = message.sessions;
    current = current && (sessions.find((s) => s.id === current.id) ?? current);
  } else if (message.type === "windows") {
    windows = message.windows;
  } else if (message.type === "attached") {
    switching = false;
    current = message.session;
    wanted = current.id;
    terminal.reset();
    show("terminal");
    if (!coarse) terminal.focus();
  } else if (message.type === "detached" && !switching) {
    current = wanted = null;
    show("picker");
    send({ type: "list" });
  } else if (message.type === "error") {
    if (switching) {
      switching = false;
      current = wanted = null;
      show("picker");
    }
    toast(message.message);
  }
  render();
}

function attach(id) {
  closeMenu();
  if (current?.id === id) return terminal.focus();
  switching = true;
  current = null;
  send({ type: "attach", id, ...size() });
}

// Windows change together with the screen, so output is the time to ask again.
let windowsTimer = null;
function refreshWindows() {
  windowsTimer ??= setTimeout(() => {
    windowsTimer = null;
    if (current && !document.hidden) send({ type: "windows" });
  }, 1000);
}

setInterval(() => { if (!document.hidden) send({ type: "list" }); }, 5000);
document.addEventListener("visibilitychange", () => {
  if (document.hidden) return;
  if (backend && !socket) open();
  else send({ type: "list" });
});

/* ---------- Page ---------- */

function show(view) { document.body.dataset.view = view; }

function element(tag, className, ...children) {
  const node = document.createElement(tag);
  node.className = className;
  node.append(...children);
  return node;
}

function icon(name) {
  const svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
  const use = document.createElementNS("http://www.w3.org/2000/svg", "use");
  use.setAttribute("href", "#i-" + name);
  svg.append(use);
  return svg;
}

function ago(seconds) {
  const minutes = Math.round((Date.now() / 1000 - seconds) / 60);
  if (minutes < 1) return "active now";
  if (minutes < 60) return `active ${minutes} min ago`;
  if (minutes < 48 * 60) return `active ${Math.round(minutes / 60)} h ago`;
  return `active ${Math.round(minutes / 1440)} days ago`;
}

const windowsOf = (s) => (s.windows === 1 ? "1 window" : `${s.windows} windows`);

function sessionRow(session) {
  const name = element("b", session.clients > 0 ? "attached" : "", element("span", "", session.name));
  const button = element("button", "session", name, element("small", "", `${session.command} · ${session.path}`));
  button.type = "button";
  button.dataset.id = session.id;
  const action = (title, iconName, run) => {
    const b = element("button", "icon-button small", icon(iconName));
    b.type = "button";
    b.title = title;
    b.setAttribute("aria-label", `${title} ${session.name}`);
    b.addEventListener("click", run);
    return b;
  };
  button.addEventListener("click", () => attach(session.id));
  const actions = element("div", "row-actions",
    action("Rename", "edit", () => renameSession(session)),
    action("Close", "close", () => killSession(session)));
  return element("li", session.id === current?.id ? "selected" : "", button, actions);
}

function sessionCard(session) {
  const title = element("h3", session.clients > 0 ? "attached" : "", element("span", "", session.name));
  const card = element("button", "card", icon("terminal"), title,
    element("p", "", `${session.command} · ${session.path}`),
    element("p", "meta", `${windowsOf(session)} · ${ago(session.activity)}`));
  card.type = "button";
  card.addEventListener("click", () => attach(session.id));
  return card;
}

function newCard() {
  const card = element("button", "card", icon("plus"), element("h3", "", "New session"),
    element("p", "", "Starts a shell that keeps running after you close this page."));
  card.type = "button";
  card.addEventListener("click", newSession);
  return card;
}

function windowTab(w) {
  const name = element("button", "", `${w.index} ${w.name}`);
  name.type = "button";
  name.title = w.active ? "Rename window" : "Switch to window";
  if (w.active) name.setAttribute("aria-current", "true");
  name.addEventListener("click", () => {
    if (w.active) return renameWindow(w);
    send({ type: "select-window", id: w.id });
    terminal.focus();
  });
  const tab = element("div", w.active ? "tab selected" : "tab", name);
  if (w.active) {
    const close = element("button", "icon-button small", icon("close"));
    close.type = "button";
    close.title = "Close window";
    close.setAttribute("aria-label", `Close window ${w.name}`);
    close.addEventListener("click", () => closeWindow(w));
    tab.append(close);
  }
  return tab;
}

let drawnWindows = "";
function renderWindows() {
  const next = JSON.stringify(windows);
  if (next === drawnWindows) return;
  drawnWindows = next;
  const add = element("button", "icon-button small", icon("plus"));
  add.type = "button";
  add.title = "New window";
  add.setAttribute("aria-label", "New window");
  add.addEventListener("click", () => { send({ type: "new-window" }); terminal.focus(); });
  $("tabs").replaceChildren(...windows.map(windowTab), add);
  document.querySelector(".tab.selected")?.scrollIntoView({ block: "nearest", inline: "nearest" });

  const shown = windows.find((w) => w.active);
  const single = !shown || shown.panes < 2;
  for (const action of ["next-pane", "zoom-pane"]) document.querySelector(`[data-tmux=${action}]`).disabled = single;
  document.querySelector("[data-tmux=zoom-pane]").setAttribute("aria-pressed", String(Boolean(shown?.zoomed)));
}

let drawn = "";
function render() {
  renderWindows();
  const online = isOpen();
  const state = online ? "online" : backend ? "busy" : "offline";
  $("state").dataset.state = state;
  $("state").textContent = { online: "Connected", busy: everOpened ? "Reconnecting…" : "Connecting…", offline: "Not connected" }[state];
  $("connection").hidden = !backend;
  $("host").textContent = backend.replace(/^https?:\/\//, "");
  for (const button of document.querySelectorAll("[data-action=new]")) button.disabled = !online;
  notice(!online && backend && !everOpened && failures > 0);

  if (current) {
    $("title").textContent = current.name;
    $("subtitle").textContent = `${current.command} · ${current.path} · ${windowsOf(current)}`;
  }
  document.title = current ? `${current.name} · Remote Terminal` : "CF Remote Terminal";

  const query = $("filter").value.trim().toLowerCase();
  const visible = sessions.filter((s) => `${s.name} ${s.command} ${s.path}`.toLowerCase().includes(query));
  $("sessions-hint").hidden = visible.length > 0;
  $("sessions-hint").textContent = !online && !sessions.length ? "Connect to see the tmux sessions on your computer."
    : sessions.length ? "No session matches." : "No sessions yet. Start one with the plus button.";

  // Redrawing only on changes keeps the focus and hover in place.
  const next = JSON.stringify([visible, current?.id, online]);
  if (next === drawn) return;
  drawn = next;
  const focused = document.activeElement?.dataset?.id;
  $("sessions").replaceChildren(...visible.map(sessionRow));
  $("session-cards").replaceChildren(...visible.map(sessionCard), newCard());
  if (focused) document.querySelector(`[data-id="${CSS.escape(focused)}"]`)?.focus();
}

function notice(visible) {
  $("notice").hidden = !visible;
  if (!visible || $("notice").dataset.for === backend) return;
  $("notice").dataset.for = backend;
  const link = element("a", "", "open the backend address");
  link.href = backend;
  link.target = "_blank";
  link.rel = "noopener";
  $("notice").replaceChildren("The backend did not accept the connection. If you have not signed in to it yet, ", link,
    " once in a new tab. Otherwise check that the backend and cloudflared are running. Trying again automatically.");
}

let toastTimer;
function toast(text) {
  $("toast").textContent = text;
  $("toast").hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { $("toast").hidden = true; }, 5000);
}

function closeMenu() {
  document.body.classList.remove("menu-open");
  $("menu").setAttribute("aria-expanded", "false");
}
$("menu").addEventListener("click", () => {
  const isOpenNow = document.body.classList.toggle("menu-open");
  $("menu").setAttribute("aria-expanded", String(isOpenNow));
});
$("backdrop").addEventListener("click", closeMenu);
document.addEventListener("keydown", (event) => { if (event.key === "Escape") closeMenu(); });

/* ---------- Dialogs ---------- */

// Resolves to the entered text ("" without an input), or null when cancelled.
function ask({ title, text, action, input = null, danger = false }) {
  closeMenu();
  $("dialog-title").textContent = title;
  $("dialog-text").textContent = text;
  $("dialog-input").hidden = input === null;
  $("dialog-input").value = input ?? "";
  $("dialog-ok").textContent = action;
  $("dialog-ok").className = danger ? "button danger" : "button primary";
  $("dialog").returnValue = "";
  $("dialog").showModal();
  if (input !== null) $("dialog-input").select();
  return new Promise((resolve) => {
    $("dialog").addEventListener("close", () => resolve($("dialog").returnValue === "ok" ? $("dialog-input").value.trim() : null), { once: true });
  });
}
$("dialog-cancel").addEventListener("click", () => $("dialog").close());

async function newSession() {
  const name = await ask({ title: "New session", text: "A name is optional.", action: "Start", input: "" });
  if (name === null) return;
  switching = true;
  current = null;
  send({ type: "create", name, ...size() });
}

async function renameSession(session) {
  const name = await ask({ title: "Rename session", text: "Its windows and programs are not affected.", action: "Rename", input: session.name });
  if (name) send({ type: "rename", id: session.id, name });
}

async function killSession(session) {
  const text = `This ends everything running in it (${windowsOf(session)}). To leave it running, use Detach instead.`;
  if ((await ask({ title: `Close “${session.name}”?`, text, action: "Close session", danger: true })) !== null) send({ type: "kill", id: session.id });
}

async function renameWindow(w) {
  const name = await ask({ title: "Rename window", text: "The programs in it are not affected.", action: "Rename", input: w.name });
  if (name) send({ type: "rename-window", id: w.id, name });
  terminal.focus();
}

async function closeWindow(w) {
  const last = windows.length === 1 ? " It is the only window, so the session ends too." : "";
  if ((await ask({ title: `Close window “${w.name}”?`, text: `This ends everything running in it.${last}`, action: "Close window", danger: true })) !== null) send({ type: "close-window", id: w.id });
  terminal.focus();
}

async function onPane(action) {
  if (action === "close-pane") {
    const last = windows.length === 1 && windows[0].panes === 1 ? " It is the only one, so the session ends too." : "";
    if ((await ask({ title: "Close this pane?", text: `This ends the program running in it.${last}`, action: "Close pane", danger: true })) === null) return;
  }
  send({ type: action });
  terminal.focus();
}

/* ---------- Events ---------- */

for (const button of document.querySelectorAll("[data-tmux]")) button.addEventListener("click", () => onPane(button.dataset.tmux));

$("connect").addEventListener("submit", (event) => {
  event.preventDefault();
  const url = new URL($("backend").value.trim());
  const local = ["localhost", "127.0.0.1"].includes(url.hostname);
  if (url.protocol !== "https:" && !(url.protocol === "http:" && local)) return toast("Use an https:// address.");
  connect(url.origin);
});
$("disconnect").addEventListener("click", () => { closeMenu(); disconnect(); });
$("detach").addEventListener("click", () => send({ type: "detach" }));
$("home").addEventListener("click", () => { if (current) send({ type: "detach" }); });
function expand(on) {
  document.body.classList.toggle("expanded", on);
  storage.set("expanded", on ? "yes" : "no");
  terminal.focus();
}
$("expand").addEventListener("click", () => expand(true));
$("shrink").addEventListener("click", () => expand(false));
$("filter").addEventListener("input", render);
$("filter").addEventListener("keydown", (event) => {
  if (event.key === "Enter") document.querySelector("#sessions .session")?.click();
});
document.querySelector(".sidebar [data-action=new]").addEventListener("click", newSession);

render();
document.body.classList.toggle("expanded", storage.get("expanded") === "yes");
$("backend").value = document.querySelector("meta[name=backend]").content || (storage.get("backend") ?? "");
if ($("backend").value) connect($("backend").value);
