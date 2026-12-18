// Native audio controls stay usable without JS. When comparing, switch to
// the same point in a different take without playing both over one another.
export default {
  mounted() {
    this.play = ({target}) => {
      if (!target.matches("audio")) return
      const previous = this.active
      if (previous && previous !== target) {
        const position = previous.currentTime
        previous.pause()
        if (this.el.querySelector("[data-sync]")?.checked && !previous.ended &&
            position < target.duration) target.currentTime = position
      }
      this.active = target
    }
    this.el.addEventListener("play", this.play, true)
  },
  destroyed() {
    this.el.removeEventListener("play", this.play, true)
    this.active?.pause()
  }
}
