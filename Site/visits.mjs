// Call once on a downloads page. The game plugin never loads this module.
export function countVisits() {
  if (navigator.globalPrivacyControl || navigator.doNotTrack === "1" || !navigator.sendBeacon) return;
  const { version } = document.body.dataset;

  function count(event, detail) {
    navigator.sendBeacon("/event", JSON.stringify({ event, detail, version }));
  }

  count("view");

  // A section counts once, after a second on screen, so that jumping to the downloads skips the rest.
  const waits = new Map();
  const seen = new IntersectionObserver((entries) => {
    for (const { target, isIntersecting } of entries) {
      clearTimeout(waits.get(target));
      if (!isIntersecting) continue;
      waits.set(target, setTimeout(() => {
        seen.unobserve(target);
        count("scroll", target.dataset.scroll);
      }, 1000));
    }
  }, { rootMargin: "-50% 0px" });
  document.querySelectorAll("[data-scroll]").forEach((section) => seen.observe(section));

  document.querySelectorAll("[data-download]").forEach((link) => {
    link.addEventListener("click", () => count("download", link.dataset.download));
  });
}
