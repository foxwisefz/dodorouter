import {exampleTrace, experiment} from "../../sdk/examples/walkbot-policy.mjs"

const seconds = ms => (ms / 1000).toFixed(1) + " s"

// Both policies run locally with exactly the same observed inputs.
export async function simulate(writerMs, synthesisMs) {
  return Promise.all([true, false].map(async cancel => {
    const run = await experiment(exampleTrace, cancel, {writerMs, synthesisMs})
    const happened = name => run.events.some(event => event.name === name)
    let note = "Work continued through the speech signal."
    if (happened("story.generation.cancelled")) note = "Speech cancelled the job. The repeat restarted it."
    if (happened("playback.interrupted")) note = "Playback had begun. Speech stopped it."
    return {ms: run.comparison.first_playback_ms.alternative, note}
  }))
}

export const ReplayLab = {
  mounted() {
    const find = selector => this.el.querySelector(selector)
    const writer = find("#replay-writer")
    const synthesis = find("#replay-synthesis")
    this.refresh = async () => {
      const writerMs = Number(writer.value)
      const synthesisMs = Number(synthesis.value)
      find("[data-writer-time]").textContent = seconds(writerMs)
      find("[data-synthesis-time]").textContent = seconds(synthesisMs)
      find("[data-compare]").href = "/experiments?view=compare&writer=" + writerMs + "&synthesis=" + synthesisMs
      const runs = await simulate(writerMs, synthesisMs)
      runs.forEach(({ms, note}, i) => {
        find(`[data-first-playback='${i}']`).textContent = seconds(ms)
        // 12 s spans the longest possible delay, including the repeat at 4 s.
        find(`[data-delay='${i}']`).style.width = (ms / 120) + "%"
        find(`[data-note='${i}']`).textContent = note
      })
      const saved = runs[0].ms - runs[1].ms
      find("[data-outcome]").textContent = saved
        ? `Playback starts ${seconds(saved)} earlier when work continues.`
        : "Both policies start playback at the same time."
    }
    this.reset = () => {
      writer.value = writer.defaultValue
      synthesis.value = synthesis.defaultValue
      return this.refresh()
    }
    this.el.addEventListener("input", this.refresh)
    find("[data-reset]").addEventListener("click", this.reset)
    return this.refresh()
  },
  destroyed() {
    this.el.removeEventListener("input", this.refresh)
    this.el.querySelector("[data-reset]").removeEventListener("click", this.reset)
  }
}
