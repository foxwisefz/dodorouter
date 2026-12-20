const get = id => document.getElementById(id)
const scene = get('scene')
const statusLine = get('status')
const pair = Math.random() < .5 ? samples : [...samples].reverse()
const labels = ['A','B']
let active, context, frame
const decoded = new Map()
const playIcon = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 3L22 12L6 21Z"/></svg>'
const stopIcon = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 5H19V19H5Z"/></svg>'

function button(action, label, css='') {
  return `<button type="button" data-action="${action}" class="${css}">${label}</button>`
}

function track(id,title,text) {
  return `<div class="track">
    <button class="play" data-action="play${id}" aria-label="Play ${title}">${playIcon}</button>
    <div class="sound">
      <div class="row"><b>${title}</b><small id="time${id}">Ready</small></div>
      <canvas aria-hidden="true" width="800" height="86" id="wave${id}"></canvas>
      <div class="controls"><details><summary>Transcript</summary><p>${text}</p></details>
      <button data-action="skip" id="skip${id}" hidden>Skip wait →</button></div>
    </div></div>`
}

function draw(id,progress=0) {
  const canvas = get('wave'+id)
  const ctx = canvas.getContext('2d')
  const peaks = media[id==='ask' ? id : pair[id].file].peaks
  ctx.clearRect(0,0,800,86)
  peaks.forEach((peak,i)=>{
    const height = Math.max(5,peak*82)
    ctx.fillStyle = i/peaks.length < progress ? '#fff' : '#82daba'
    ctx.fillRect(i*10,43-height/2,6,height)
  })
}

function stop() {
  cancelAnimationFrame(frame)
  if (!active) return
  const {id,control,source} = active
  active = null
  source?.stop()
  control.innerHTML = playIcon
  control.setAttribute('aria-label',control.getAttribute('aria-label').replace('Stop','Play'))
  get('skip'+id).hidden = true
  get('time'+id).textContent = 'Ready'
  statusLine.textContent = ''
  draw(id)
}

// Decode before starting the simulated clock. Schedule the silence and
// narration together on the audio clock, independent of animation frames.
async function play(id,control) {
  const toggle = active?.id===id
  stop()
  if (toggle) return
  const state = active = {id,control}
  const ask = id==='ask'
  const file = ask ? id : pair[id].file
  control.innerHTML = stopIcon
  control.setAttribute('aria-label',control.getAttribute('aria-label').replace('Play','Stop'))
  const time = get('time'+id)
  time.textContent = 'Loading…'
  try {
    context ??= new AudioContext()
    await context.resume()
    if (!decoded.has(file)) {
      const bytes = Uint8Array.from(atob(media[file].data), c=>c.charCodeAt(0))
      decoded.set(file,context.decodeAudioData(bytes.buffer))
    }
    const buffer = await decoded.get(file)
    if (active!==state) return
    const source = state.source = context.createBufferSource()
    source.buffer = buffer
    source.connect(context.destination)
    const start = context.currentTime
    const delay = ask ? 0 : pair[id].ready
    source.start(start+delay)
    const skip = get('skip'+id)
    skip.onclick = ()=>{
      if (ask) return onTraceReady()
      if (context.currentTime >= start+delay) return
      source.stop()
      const immediate = state.source = context.createBufferSource()
      immediate.buffer = buffer
      immediate.connect(context.destination)
      state.skipped = start+delay-context.currentTime
      immediate.start()
    }
    function update() {
      if (active!==state) return
      const elapsed = context.currentTime-start+(state.skipped||0)
      const waiting = ask ? elapsed>=buffer.duration : elapsed<delay
      const position = Math.min(buffer.duration,Math.max(0,elapsed-delay))
      if (ask && elapsed>=buffer.duration+trace.ready) {
        const tone = context.createOscillator()
        const gain = context.createGain()
        gain.gain.value=.08
        gain.gain.exponentialRampToValueAtTime(.001,context.currentTime+.24)
        tone.connect(gain).connect(context.destination)
        tone.start()
        tone.stop(context.currentTime+.25)
        return onTraceReady()
      }
      if (!ask && position>=buffer.duration) {
        stop()
        time.textContent='Played ✓'
        return
      }
      skip.hidden = !waiting
      time.textContent = waiting ? 'Waiting · '+(ask ? elapsed-buffer.duration : elapsed).toFixed(1)+' s' : position.toFixed(1)+' s'
      draw(id,position/buffer.duration)
      frame=requestAnimationFrame(update)
    }
    update()
  } catch {
    if (active!==state) return
    decoded.delete(file)
    stop()
    statusLine.textContent='Audio unavailable. Try again or open the transcript.'
  }
}

