// Schedule on the audio clock after decoding. Neither transfer time nor timer
// throttling should stretch the recorded gap before the first playable audio.
export function schedule(context, buffer, delay, ended) {
  const source = context.createBufferSource()
  source.buffer = buffer
  source.connect(context.destination)
  source.onended = ended
  const start = context.currentTime
  const opening = start + Math.max(0, Number(delay) || 0) / 1000
  source.start(opening)
  return {
    get waiting() { return context.currentTime < opening },
    get fraction() { return Math.min(1, (context.currentTime - start) / (opening + buffer.duration - start)) },
    stop() {
      source.onended = null
      source.stop()
      source.disconnect()
    }
  }
}

function state(player, status, message) {
  player.dataset.state = status
  player.querySelector("[data-message]").textContent = message
  player.querySelector("[data-play]").setAttribute("aria-pressed", String(["loading","waiting","playing"].includes(status)))
  player.querySelector("[data-skip]").hidden = status !== "waiting"
  player.querySelector(".er-progress div").style.transform = status === "ended" ? "scaleX(1)" : "scaleX(0)"
}

// Scoped to the review panel. A shortcut never submits a preference or reveal.
export function shortcut(event) {
  if (event.defaultPrevented || event.repeat || event.isComposing ||
      event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return null
  if (event.key === "Escape") return "stop"
  if (event.key === "ArrowLeft") return "previous"
  if (event.key === "ArrowRight") return "next"
  return /^[a-f]$/i.test(event.key) ? event.key.toUpperCase() : null
}

export default {
  mounted() {
    this.cache = new Map()
    this.current = this.el.querySelector("[data-case]:not([hidden])")?.dataset.case
    this.click = (event) => {
      const button = event.target.closest("button")
      if (!button) return
      if (button.dataset.open) {
        this.open(button.dataset.open)
      } else if (button.hasAttribute("data-play")) {
        const player = button.closest("[data-clip]")
        const toggleOff = this.player === player
        this.stop()
        if (!toggleOff) this.play(player)
      } else if (button.hasAttribute("data-skip") && this.track?.waiting) {
        this.track.stop()
        this.start(this.player, true)
      } else if (button.hasAttribute("phx-click")) this.stop()
    }
    this.keydown = (event) => {
      const key = shortcut(event)
      if (!key || event.target.closest("input, textarea, select, [contenteditable]")) return
      if (key === "stop") {
        if (!this.player) return
        this.stop()
      } else if (key === "previous" || key === "next") {
        const tabs = Array.from(this.el.querySelectorAll("nav [data-open]"))
        const index = tabs.findIndex(tab => tab.dataset.open === this.current)
        const tab = tabs[index + (key === "next" ? 1 : -1)]
        if (!tab) return
        this.open(tab.dataset.open)
      } else {
        const play = this.el.querySelector(`[data-case]:not([hidden]) [data-play][aria-keyshortcuts="${key}"]`)
        if (!play) return
        play.focus({preventScroll:true})
        play.click()
      }
      event.preventDefault()
    }
    this.el.addEventListener("click", this.click)
    this.el.addEventListener("keydown", this.keydown)
  },

  open(id) {
    this.stop()
    this.cache.clear()
    this.current = id
    this.updated()
    const tab = this.el.querySelector("nav [aria-current]")
    tab?.focus({preventScroll:true})
    tab?.scrollIntoView({block:"nearest",inline:"nearest"})
  },

  updated() {
    for (const section of this.el.querySelectorAll("[data-case]")) section.hidden = section.dataset.case !== this.current
    for (const tab of this.el.querySelectorAll("nav [data-open]")) {
      if (tab.dataset.open === this.current) tab.setAttribute("aria-current", "step")
      else tab.removeAttribute("aria-current")
    }
  },

  async play(player) {
    this.player = player
    const {signal} = this.request = new AbortController()
    state(player, "loading", "Loading clip…")
    try {
      this.context ??= new AudioContext()
      await this.context.resume()
      if (signal.aborted) return
      const url = player.dataset.clip
      if (!this.cache.has(url)) {
        const response = await fetch(url, {signal, mode:"same-origin"})
        if (!response.ok) throw new Error("Clip unavailable")
        const buffer = await this.context.decodeAudioData(await response.arrayBuffer())
        if (signal.aborted) return
        this.cache.set(url, buffer)
      }
      this.start(player, false)
    } catch {
      if (!signal.aborted) {
        this.stop()
        state(player, "failed", "Couldn’t play this clip. Retry")
      }
    }
  },

  start(player, skip) {
    cancelAnimationFrame(this.frame)
    const {clip, delay} = player.dataset
    this.track = schedule(this.context, this.cache.get(clip), skip ? 0 : delay, () => {
      this.stop()
      state(player, "ended", "Play again")
    })
    const bar = player.querySelector(".er-progress div")
    const draw = () => {
      const phase = this.track.waiting ? "waiting" : "playing"
      if (phase !== player.dataset.state) {
        const playing = skip ? "Playing · wait skipped" : delay ? "Playing" : "Playing · delay unavailable"
        state(player, phase, phase === "waiting" ? "Waiting for speech…" : playing)
      }
      bar.style.transform = `scaleX(${this.track.fraction})`
      this.frame = requestAnimationFrame(draw)
    }
    draw()
  },

  stop() {
    cancelAnimationFrame(this.frame)
    this.request?.abort()
    this.track?.stop()
    if (this.player) state(this.player, "idle", "Play from start")
    this.player = this.track = this.request = null
  },

  disconnected() { this.stop() },

  destroyed() {
    this.el.removeEventListener("click", this.click)
    this.el.removeEventListener("keydown", this.keydown)
    this.stop()
    this.cache.clear()
    this.context?.close()
  }
}
