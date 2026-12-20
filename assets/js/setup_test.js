// Use the actual browser-to-router ingress. LiveView alone confirms delivery
// from the stored proxy log, so an HTTP success never fabricates a result.
export const SetupTest = {
  mounted() {
    this.send = async () => {
      if (this.el.disabled) return
      const {slug, codex} = this.el.dataset
      const supplied = document.getElementById("setup-existing-key")
      const key = supplied?.value.trim() || document.getElementById("setup-router-key")?.textContent.trim()
      if (supplied) {
        if (!key) {
          supplied.value = ""
          supplied.reportValidity()
          return
        }
        supplied.value = ""
      }
      if (!key || !/^[a-z0-9-]+$/.test(slug)) return
      const prompt = "Reply with the word pong."
      const responses = codex === "true"
      const endpoint = responses ? "responses" : "chat/completions"
      const input = responses ? {input: prompt} : {messages: [{role: "user", content: prompt}]}

      this.el.disabled = true
      this.el.textContent = "Sending…"
      try {
        const response = await fetch(`/r/${slug}/v1/${endpoint}`, {
          method: "POST",
          redirect: "error",
          mode: "same-origin",
          credentials: "omit",
          headers: {"Content-Type": "application/json", Authorization: `Bearer ${key}`},
          body: JSON.stringify({model: "default", ...input}),
        })
        if (!response.ok && this.el.isConnected) this.pushEvent("test_failed", {})
      } catch {
        if (this.el.isConnected) this.pushEvent("test_failed", {})
      } finally {
        this.el.disabled = false
        this.el.textContent = "Send test request"
      }
    }
    this.el.addEventListener("click", this.send)
  },
  destroyed() {
    this.el.removeEventListener("click", this.send)
  }
}
