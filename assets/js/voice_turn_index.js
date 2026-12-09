// Turns are in DOM order. A long reply can start well above the viewport
// while its final paragraphs are still the ones being read.
export function readingTurn(turns, top, bottom, readingEdge, atPageEnd = false) {
  if (bottom <= top) return null
  const last = turns[turns.length - 1]
  if (atPageEnd && last) {
    const rect = last.getBoundingClientRect()
    if (rect.top < bottom && rect.bottom > top) return last
  }
  let low = 0
  let high = turns.length
  while (low < high) {
    const middle = Math.floor((low + high) / 2)
    if (turns[middle].getBoundingClientRect().bottom <= readingEdge) low = middle + 1
    else high = middle
  }
  for (const turn of [turns[low], turns[low - 1]]) {
    if (!turn) continue
    const rect = turn.getBoundingClientRect()
    if (rect.bottom > top && rect.top < bottom && rect.bottom > rect.top) return turn
  }
  return null
}

export const VoiceTurnIndex = {
  mounted() {
    this.nav = this.el.closest("nav")
    this.grid = this.nav.querySelector(".voice-turn-index-grid")
    this.timeline = document.getElementById("session-timeline")
    this.header = document.querySelector("body > header")
    this.readerBar = this.el.closest("#voice-session").querySelector(".voice-reader-bar")
    this.footer = document.querySelector("body > footer")
    this.schedule = () => {
      if (this.frame) return
      this.frame = requestAnimationFrame(() => {
        this.frame = null
        this.highlight()
      })
    }
    this.onJump = () => {
      this.jumpPending = true
      this.schedule()
    }
    this.nav.addEventListener("click", this.onJump)
    window.addEventListener("hashchange", this.onJump)
    document.addEventListener("scroll", this.schedule, {capture: true, passive: true})
    window.addEventListener("resize", this.schedule)
    this.resize = new ResizeObserver(this.schedule)
    this.resize.observe(this.timeline.closest(".voice-reader-body"))
    this.onJump()
  },

  updated() { this.schedule() },

  highlight() {
    const top = Math.max(0, this.header?.getBoundingClientRect().bottom ?? 0, this.readerBar.getBoundingClientRect().bottom)
    const bottom = Math.min(innerHeight, this.footer?.getBoundingClientRect().top ?? innerHeight)
    if (this.jumpPending) {
      // At the end of the document a native jump may stop short of the
      // reading edge. Honour the clicked target until the reader moves.
      const turn = document.getElementById(location.hash.slice(1))
      this.jump = turn?.parentElement === this.timeline ? {turn, top: turn.getBoundingClientRect().top} : null
      this.jumpPending = false
    }
    if (this.jump) {
      const rect = this.jump.turn.getBoundingClientRect()
      if (!this.jump.turn.isConnected || Math.abs(rect.top - this.jump.top) > 1 || rect.bottom <= top || rect.top >= bottom || top >= bottom) {
        this.jump = null
      }
    }
    const page = document.scrollingElement
    const atPageEnd = page.scrollTop > 1 && page.scrollHeight - page.clientHeight - page.scrollTop <= 1
    const current = this.jump?.turn ?? readingTurn(this.timeline.children, top, bottom, top + 20, atPageEnd)
    const active = current && this.nav.querySelector(`a[href="#${current.id}"]`)
    if (active !== this.active) {
      this.active?.removeAttribute("aria-current")
      if (active && this.grid.offsetHeight && this.grid.scrollHeight > this.grid.clientHeight) {
        const link = active.getBoundingClientRect()
        const grid = this.grid.getBoundingClientRect()
        if (link.top < grid.top) this.grid.scrollTop += link.top - grid.top
        else if (link.bottom > grid.bottom) this.grid.scrollTop += link.bottom - grid.bottom
      }
    }
    if (active?.getAttribute("aria-current") !== "location") active?.setAttribute("aria-current", "location")
    this.active = active
  },

  destroyed() {
    cancelAnimationFrame(this.frame)
    this.resize.disconnect()
    this.nav.removeEventListener("click", this.onJump)
    window.removeEventListener("hashchange", this.onJump)
    document.removeEventListener("scroll", this.schedule, true)
    window.removeEventListener("resize", this.schedule)
  },
}
