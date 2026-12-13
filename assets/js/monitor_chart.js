// Monitor charts (CymphoWeb.MonitorLive.Readings): hover and arrow-key readout of a
// server-rendered plot. Each focusable .mon-plot carries data-tips, one label per slot
// ("13:59 UTC · 9.4 GiB"); the readout goes to the plot's sibling .mon-tip, a polite live
// region that stays in the page (visually hidden by .sr until shown), through textContent.
// Listeners are delegated once, so LiveView patches need no hook.
const PLOT = ".mon-plot[data-tips]";

function tipsOf(plot) {
  try {
    const tips = JSON.parse(plot.dataset.tips || "[]");
    return Array.isArray(tips) ? tips : [];
  } catch (_e) {
    return [];
  }
}

function show(plot, index) {
  const tips = tipsOf(plot);
  if (tips.length === 0) return;
  const i = Math.max(0, Math.min(tips.length - 1, index));
  const left = `${((i + 0.5) * 100) / tips.length}%`;
  const hair = plot.querySelector(".mon-hair");
  const tip = plot.parentElement?.querySelector(".mon-tip");
  plot.dataset.at = String(i);
  if (hair) {
    hair.hidden = false;
    hair.style.left = left;
  }
  if (tip) {
    tip.textContent = String(tips[i]);
    tip.classList.remove("sr");
    // Keep the whole readout over the plot at either end.
    const half = tip.offsetWidth / 2;
    const x = ((i + 0.5) / tips.length) * plot.clientWidth;
    tip.style.left = `${Math.min(Math.max(x, half), plot.clientWidth - half)}px`;
  }
}

function hide(plot) {
  delete plot.dataset.at;
  plot.querySelector(".mon-hair")?.setAttribute("hidden", "");
  plot.parentElement?.querySelector(".mon-tip")?.classList.add("sr");
}

document.addEventListener("pointermove", (e) => {
  const plot = e.target.closest?.(PLOT);
  if (!plot) return;
  const rect = plot.getBoundingClientRect();
  if (rect.width === 0) return;
  show(plot, Math.floor(((e.clientX - rect.left) / rect.width) * tipsOf(plot).length));
});

document.addEventListener("pointerout", (e) => {
  const plot = e.target.closest?.(PLOT);
  if (plot && !plot.contains(e.relatedTarget) && document.activeElement !== plot) hide(plot);
});

document.addEventListener("focusin", (e) => {
  if (e.target.matches?.(PLOT)) show(e.target, tipsOf(e.target).length - 1);
});

document.addEventListener("focusout", (e) => {
  if (e.target.matches?.(PLOT)) hide(e.target);
});

document.addEventListener("keydown", (e) => {
  const plot = e.target;
  if (!plot.matches?.(PLOT)) return;
  const last = tipsOf(plot).length - 1;
  const at = plot.dataset.at === undefined ? last : Number(plot.dataset.at);
  const next = {ArrowLeft: at - 1, ArrowRight: at + 1, Home: 0, End: last}[e.key];
  if (next === undefined) return;
  e.preventDefault();
  show(plot, next);
});
