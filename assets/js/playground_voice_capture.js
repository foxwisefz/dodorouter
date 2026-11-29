// The project serves one JavaScript bundle. AudioWorklet executes this small
// processor in its own rendering thread, independently of LiveView DOM updates.
export const captureModule = `
registerProcessor("dodo-voice-capture", class extends AudioWorkletProcessor {
  constructor({processorOptions}) {
    super()
    this.rate = processorOptions.rate
    this.chunkBytes = Math.round(this.rate / 50) * 2
    this.chunk = new DataView(new ArrayBuffer(this.chunkBytes))
    this.offset = 0
    this.sum = 0
    this.weight = 0
  }

  process([channels]) {
    if (!channels[0]) return true
    for (const sample of channels[0]) {
      // Average each target sample over its exact window in the microphone
      // clock. Carry fractional windows across rendering blocks (e.g. 44.1kHz).
      let remaining = this.rate
      while (remaining > 0) {
        const take = Math.min(remaining, sampleRate - this.weight)
        this.sum += sample * take
        this.weight += take
        remaining -= take
        if (this.weight === sampleRate) {
          const value = Math.max(-1, Math.min(1, this.sum / this.weight))
          this.chunk.setInt16(this.offset, Math.round(value * (value < 0 ? 32768 : 32767)), true)
          this.sum = this.weight = 0
          this.offset += 2
          if (this.offset === this.chunkBytes) {
            this.port.postMessage(this.chunk.buffer, [this.chunk.buffer])
            this.chunk = new DataView(new ArrayBuffer(this.chunkBytes))
            this.offset = 0
          }
        }
      }
    }
    return true
  }
})
`
