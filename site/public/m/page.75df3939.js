// The clips: each loads near the screen, plays while it's on it, and pauses at a tap. Nothing plays by itself with reduced motion or data saving.
const still = matchMedia("(prefers-reduced-motion: reduce)").matches || Boolean(navigator.connection?.saveData);
const mode = matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
const kinds = ['video/webm; codecs="av01.0.09M.08"', 'video/mp4; codecs="hvc1.1.6.L123.B0"', "video/mp4"];
const load = (video) => {
  if (video.children.length) return;
  video.dataset[mode].split(" ").forEach((src, i) => video.append(Object.assign(document.createElement("source"), { src, type: kinds[i] })));
  // If none of the three loads, it goes back to its picture and play button, so the next tap tries again.
  video.lastElementChild.addEventListener("error", () => { video.pause(); video.replaceChildren(); });
  video.load();
};
const start = (video) => { load(video); video.play().catch(() => {}); };
for (const clip of document.querySelectorAll(".clip")) {
  const video = clip.querySelector("video"), button = clip.querySelector(".play");
  let paused = still, seen = false;
  const show = () => { clip.classList.toggle("playing", !video.paused); button.setAttribute("aria-label", video.paused ? "Play the clip" : "Pause the clip"); };
  video.addEventListener("play", show); video.addEventListener("pause", show);
  video.addEventListener("playing", () => clip.classList.add("ready"));
  clip.addEventListener("click", () => { paused = !video.paused; if (paused) video.pause(); else start(video); });
  const watch = () => {
    new IntersectionObserver(([e]) => { if (e.isIntersecting && !still) load(video); }, { rootMargin: "400px" }).observe(clip);
    new IntersectionObserver(([e]) => { seen = e.isIntersecting; if (seen && !paused) start(video); else if (!seen) video.pause(); }, { threshold: .3 }).observe(clip);
  };
  if (document.readyState === "complete") watch(); else addEventListener("load", watch, { once: true });
  clip.play = () => { paused = false; start(video); };
}
// The clip at the top is one take in three parts. A name jumps to its part, and its line fills as the part plays.
const top_ = document.querySelector(".stage .clip"), film = top_.querySelector("video"), names = [...document.querySelectorAll(".parts button")], at = names.map((n) => Number(n.dataset.at));
names.forEach((name, i) => name.addEventListener("click", () => {
  const go = () => { film.currentTime = at[i] + .02; top_.play(); };
  load(film); if (film.readyState > 0) go(); else film.addEventListener("loadedmetadata", go, { once: true });
}));
(function tick() {
  const now = film.currentTime, end = film.duration || 21.667;
  names.forEach((name, i) => {
    const to = at[i + 1] ?? end, on = now >= at[i] && now < to || i === names.length - 1 && now >= to;
    if (on) name.setAttribute("aria-current", "true"); else name.removeAttribute("aria-current");
    name.querySelector("i").style.transform = `scaleX(${on ? Math.min(1, (now - at[i]) / (to - at[i])) : 0})`;
  });
  requestAnimationFrame(tick);
})();
