"use strict";
const term = new Terminal({
  cols: 90, rows: 24, screenReaderMode: true, scrollback: 3000, cursorBlink: true,
  fontFamily: "Menlo, monospace", fontSize: 14,
  theme: { background: "#18201f", foreground: "#eef1eb", cursor: "#f3db93" }
});
const panel = document.getElementById("console");
term.open(panel);
function fit() {
  const screen = panel.querySelector(".xterm-screen");
  if (!screen || !screen.offsetWidth || !screen.offsetHeight) return;
  const scale = Math.min(1.5, (innerWidth-24)/screen.offsetWidth, (innerHeight-20)/screen.offsetHeight);
  if (scale > 0) panel.style.transform = "scale("+scale+")";
}
new ResizeObserver(fit).observe(document.documentElement);
requestAnimationFrame(fit);
term.onData(data => window.webkit.messageHandlers.vmInput.postMessage(data));
window.vmOutput = base64 => {
  const bytes = Uint8Array.from(atob(base64), c => c.charCodeAt(0));
  term.write(bytes);
};
panel.addEventListener("pointerdown", () => requestAnimationFrame(() => term.focus()));
term.focus();
window.webkit.messageHandlers.vmReady.postMessage(true);
