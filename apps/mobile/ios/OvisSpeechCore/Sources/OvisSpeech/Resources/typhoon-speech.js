// Web Speech recognition that routes each take to a model (models.json, injected as window.__stt) by language or
// the in-chat menu: a sherpa model runs natively in the app (main.m), the "webkit" one is the page's own recognizer
// (Apple's), which is what Ovis uses by default. Only the slice Ovis's voice.ts uses: lang, continuous, interimResults,
// on* handlers, start/stop/abort.
(() => {
  const bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.typhoon;
  if (!bridge) return;
  const models = (window.__stt && window.__stt.models) || [];
  const Native = window.SpeechRecognition || window.webkitSpeechRecognition;  // taken before the override below
  const live = new Map();
  const documentId = Array.from(crypto.getRandomValues(new Uint32Array(4))).join("-");
  let next = 1;
  let lastLang = "";

  // The in-chat menu's state, kept by this origin: choice is "auto" or a model id that every take uses until Auto
  // is picked again; prefer remembers the last model picked per language, which Auto then uses for that language.
  const KEY = "ovis-th:stt";  // the app's first name: renaming it would drop saved choices
  const byId = (id) => models.find((m) => m.id === id);
  let state = { choice: "auto", prefer: {} };
  try { Object.assign(state, JSON.parse(localStorage.getItem(KEY))); } catch {}
  if (state.choice !== "auto" && !byId(state.choice)) state.choice = "auto";
  const chosen = () => (state.choice !== "auto" ? byId(state.choice) : null);

  const primary = (lang) => String(lang || "").split(/[-_]/)[0].toLowerCase();
  const autoRoute = (lang) => {
    const p = primary(lang);
    const preferred = byId(state.prefer[p]);
    return (preferred && (preferred.langs.includes(p) || preferred.langs.includes("*")) ? preferred : null) ||
      models.find((m) => m.langs.includes(p)) || models.find((m) => m.langs.includes("*"));
  };
  const route = (lang) => chosen() || autoRoute(lang);
  // Each take routes on the lang Ovis passes. The badge guesses it beforehand: Ovis's Dictation language (its
  // device key, or the settings select while it changes), else what Ovis's Auto gave last, else its UI locale.
  let ovisPick = null;
  const ovisSetting = () => {
    if (ovisPick) return ovisPick;
    try { return JSON.parse(localStorage.getItem("ovis:voice-language")) || "auto"; } catch { return "auto"; }
  };
  const ovisLang = () => {
    const set = ovisSetting();
    return set !== "auto" ? set : lastLang || document.documentElement.lang || navigator.language;
  };
  const effectiveLang = (asked) => (chosen() ? chosen().menu[0].lang : asked || ovisLang());

  const call = (r, name, event) => { try { r["on" + name] && r["on" + name](event); } catch (e) { console.error(e); } };

  class TyphoonRecognition {
    constructor() {
      this.lang = "";
      this.continuous = false;
      this.interimResults = false;
      this.maxAlternatives = 1;
      this.onstart = this.onaudiostart = this.onresult = this.onerror = this.onend = null;
      this._id = 0;
      this._native = null;
    }
    start() {
      if (this._id || this._native) throw new DOMException("recognition has already started", "InvalidStateError");
      const lang = effectiveLang(this.lang);
      if (!chosen() && ovisSetting() === "auto" && this.lang) { lastLang = this.lang; paint(); }
      const model = route(lang);
      if (!model || model.engine === "webkit") return this._startNative(lang);
      this._id = next++;
      live.set(this._id, this);
      bridge.postMessage({ cmd: "start", document: documentId, id: this._id, model: model.id });
    }
    // synchronous on purpose: iOS starts the page's recognizer only inside the tap that asked for it
    _startNative(lang) {
      if (!Native) {
        setTimeout(() => { call(this, "error", { error: "service-not-allowed" }); call(this, "end", {}); });
        return;
      }
      const n = new Native();
      Object.assign(n, { lang, continuous: this.continuous, interimResults: this.interimResults, maxAlternatives: this.maxAlternatives });
      for (const name of ["start", "audiostart", "result", "error", "end"]) {
        n["on" + name] = (event) => { if (name === "end") this._native = null; call(this, name, event); };
      }
      this._native = n;
      n.start();
    }
    stop() {
      if (this._native) this._native.stop();
      else if (this._id) bridge.postMessage({ cmd: "stop", document: documentId, id: this._id });
    }
    abort() {
      if (this._native) this._native.abort();
      else if (this._id) bridge.postMessage({ cmd: "abort", document: documentId, id: this._id });
    }
  }
  addEventListener("pagehide", () => { for (const take of live.values()) take.abort(); });

  // A same-origin reload also starts numbering takes at one.
  window.__typhoon = (owner, id, name, data) => {
    if (owner !== documentId) return;
    const r = live.get(id);
    if (!r) return;
    if (name === "audiostart") { call(r, "start", {}); call(r, "audiostart", {}); }
    else if (name === "result") {
      const result = { 0: { transcript: data, confidence: 1 }, length: 1, isFinal: true };
      call(r, "result", { resultIndex: 0, results: { 0: result, length: 1 } });
    } else if (name === "error") call(r, "error", { error: data });
    else if (name === "end") { live.delete(id); r._id = 0; call(r, "end", {}); }
  };

  // A badge on Ovis's mic names the language the next take listens in. It lives in a style element of ours,
  // not in Ovis's React tree, which would drop nodes it did not make.
  const style = document.createElement("style");
  function paint() {
    const lang = effectiveLang("");
    const model = route(lang);
    const badge = (model && model.badge) || primary(lang).toUpperCase();
    style.textContent =
      ".voice-mic{-webkit-touch-callout:none;-webkit-user-select:none;user-select:none}" +
      `.voice-mic-wrap::after{content:${JSON.stringify(badge)};position:absolute;right:-3px;bottom:-3px;` +
      "padding:1px 3px;border-radius:5px;font:600 8px/1.1 -apple-system,system-ui,sans-serif;letter-spacing:.02em;" +
      "background:var(--accent,#e0703a);color:#fff;pointer-events:none}";
  }
  // The menu is built here, where routing lives; the app only shows it and calls __sttChoose with the pick.
  window.__sttMenu = () => {
    const auto = !chosen();
    const items = [{ id: "auto", title: `${auto ? "✓ " : ""}Auto · follow Ovis (now ${autoRoute(ovisLang())?.name ?? "none"})` }];
    for (const m of models) {
      for (const entry of m.menu || []) {
        const usedByAuto = auto && route(entry.lang) === m;
        items.push({ id: m.id, title: `${state.choice === m.id ? "✓ " : ""}${entry.label} · ${m.name}${usedByAuto ? "  (Auto)" : ""}` });
      }
    }
    bridge.postMessage({ cmd: "menu", items });
  };
  window.__sttChoose = (id) => {
    const m = byId(id);
    state.choice = m ? id : "auto";
    if (m) state.prefer[primary(m.menu[0].lang)] = id;
    try { localStorage.setItem(KEY, JSON.stringify(state)); } catch {}
    paint();
  };
  addEventListener("change", (e) => {
    if (e.target && e.target.id === "settings-voice-language") { ovisPick = e.target.value; paint(); }
  }, true);
  paint();
  const mount = () => document.head.appendChild(style);
  if (document.head) mount(); else document.addEventListener("DOMContentLoaded", mount);

  // Hold the mic to pick the language; a tap still dictates. Capture phase runs before Ovis's own handlers.
  let holdTimer = 0, held = false, startX = 0, startY = 0;
  const micOf = (e) => (e.target instanceof Element ? e.target.closest(".voice-mic") : null);
  const cancelHold = () => { clearTimeout(holdTimer); holdTimer = 0; };
  addEventListener("pointerdown", (e) => {
    held = false;
    const mic = micOf(e);
    if (!mic || mic.disabled || !e.isPrimary) return;
    startX = e.clientX; startY = e.clientY;
    cancelHold();
    holdTimer = setTimeout(() => { holdTimer = 0; held = true; window.__sttMenu(); }, 500);
  }, true);
  addEventListener("pointermove", (e) => { if (holdTimer && Math.hypot(e.clientX - startX, e.clientY - startY) > 10) cancelHold(); }, true);
  addEventListener("pointerup", cancelHold, true);
  addEventListener("pointercancel", cancelHold, true);
  addEventListener("click", (e) => {
    if (held && micOf(e)) { held = false; e.preventDefault(); e.stopImmediatePropagation(); }
  }, true);

  for (const key of ["SpeechRecognition", "webkitSpeechRecognition"]) {
    try { Object.defineProperty(window, key, { value: TyphoonRecognition, configurable: true, writable: true }); }
    catch { window[key] = TyphoonRecognition; }
  }
})();
