const preference = "dodo.session.order"
export const SessionReader = {
  mounted() {
    this.paused = false
    this.track = () => {
      const paused = this.el.querySelector("#session-timeline")?.getBoundingClientRect().top < 60
      if (paused === this.paused) return
      this.paused = paused
      this.pushEvent("reading", {paused})
    }
    this.click = e => {
      const order = e.target.closest("[data-session-order]")?.dataset.sessionOrder
      if (order) {
        try { localStorage.setItem(preference, order) } catch {}
      }
      if (e.target.closest("#show-latest")) {
        window.scrollTo({top: 0, behavior: "instant"})
        this.paused = false
      }
    }
    this.el.addEventListener("click", this.click)
    window.addEventListener("scroll", this.track, {passive: true})
    this.track()
    if (!location.search && !location.hash) {
      try {
        if (localStorage.getItem(preference) === "oldest" && this.el.dataset.order !== "oldest") {
          this.el.querySelector("#order-oldest")?.click()
        }
      } catch {}
    }
  },
  destroyed() {
    window.removeEventListener("scroll", this.track)
    this.el.removeEventListener("click", this.click)
  }
}
