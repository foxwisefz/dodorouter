const get = id => document.getElementById(id)
const scene = get('scene')
const statusLine = get('status')
const pair = Math.random() < .5 ? samples : [...samples].reverse()
const labels = ['A','B']
let choice, active, context, frame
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
      if (ask) return show('trace')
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
        return show('trace')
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

function reveal() {
  const [current,next] = samples
  const title = choice==='tie' ? 'No preference. What about the wait?' :
    choice===undefined ? 'Here’s what changed.' :
    pair[choice]===current ? 'You liked the original, even with the wait.' : 'You picked the faster storyteller.'
  const price = s => '$'+(s.writing+s.speech).toFixed(3)
  const label = s => labels[pair.indexOf(s)]
  return `<h2>${title}</h2><p>One story · Illustrative results · ${choice===undefined ? "No vote" : choice==="tie" ? "No preference" : "You chose "+labels[choice]}</p>
    <table><thead><tr><th>Writer</th><th>${label(current)} · Current</th><th>${label(next)} · New</th></tr></thead>
    <tbody><tr><td>First audio ready</td><td>${current.ready} s</td><td>${next.ready} s</td></tr>
    <tr><td>Est. list cost</td><td>${price(current)}</td><td>${price(next)}</td></tr>
    <tr><td>Narrator</td><td>Same</td><td>Same</td></tr></tbody></table>
    <p>The new writer had audio ready ${(current.ready-next.ready).toFixed(1)} seconds sooner. Would you make the same choice on ten more stories?</p>
    <small>Writing + narration for this opening. Timing excludes queues and device playback.</small>
    <div class="row">${button('review','Review the change →','primary')}${button('listen','Listen again')}</div>`
}

function show(page,focus=true) {
  stop()
  statusLine.textContent=''
  const pages = {
    intro:()=>`<h2>Every call succeeded.<br>So why the long pause?</h2>
      <blockquote>“${request}”</blockquote>
      ${track('ask','Hear the request and the wait',request)}
      <div class="row">${button('trace','See where the time went →','primary')}<small>Prepared audio</small></div>`,
    trace:()=>`<h2>${trace.ready} seconds to first audio.</h2>
      <p>Writing starts at 0.0 s. The narrator can start as soon as the first sentence arrives.</p>
      <div class="timing"><span style="flex:33"></span><span style="flex:9"></span></div>
      <div class="row"><strong>Writing · 3.3 s</strong><strong>Narration · 0.9 s</strong></div>
      <p>Over three seconds passed before the narrator had a sentence to read. What if we changed the writer?</p>
      <small>Audio ready at the server. Device playback unknown.</small>
      <div class="row">${button('plan','Preview comparison →','primary')}${button('intro','Back')}</div>`,
    plan:()=>`<h2>One story, two writers.</h2><blockquote>“${request}”</blockquote>
      <p>Compare a fresh take from the current writer with one from a new model. Same prompt, narrator and voice settings.</p>
      <small>Two prepared openings · About 30 seconds each · Free to play</small>
      <div class="row">${button('listen','Listen blind →','primary')}${button('trace','Back')}</div>`,
    listen:()=>`<h2>Which story would you keep?</h2>
      <p>“${request}”</p>
      <small>Two writers · Same voice · Includes the wait · Free to play</small>
      ${pair.map((s,i)=>track(i,'Story '+labels[i],s.text)).join('')}
      <div class="row">${['Prefer A','Prefer B','No preference'].map((text,i)=>button('vote'+i,text,'choice')).join('')}</div>
      <div class="row">${button('reveal','Reveal the writers →','primary')}${button('intro','Hear the original request')}</div>`,
    reveal,
    review:()=>`<h2>Review the change.</h2><p>Storytime / Story writing</p>
      <table><tbody><tr><td>Writer</td><td>Current → New</td></tr>
      <tr><td>Voice &amp; speech settings</td><td>Unchanged</td></tr>
      <tr><td>Provider connection</td><td>Unchanged</td></tr></tbody></table>
      <p>In DodoRouter, review an eligible routing change and apply it only when you’re ready.</p>
      <small>Sample draft · Nothing here changes production.</small>
      <div class="row"><a class="primary" href="https://www.dodorouter.com/docs/quickstart/">Try it on my app ↗</a>${button('keep','Keep current writer')}</div>
      <div class="row">${button('reveal','← Results')}</div>`,
    keep:()=>`<h2>Keep the original.</h2><p>The current writer stays. One story is a starting point. Try another comparison on your own examples.</p>
      <div class="row"><a class="primary" href="https://www.dodorouter.com/docs/quickstart/">Connect your app ↗</a>${button('listen','Listen again')}</div>`
  }
  scene.innerHTML=pages[page]()
  if (page==='intro') draw('ask')
  if (page==='listen') {
    pair.forEach((_,i)=>draw(i))
    markChoice()
  }
  if (focus) {
    get('studio').focus({preventScroll:true})
    get('studio').scrollIntoView({block:'nearest'})
  }
}
function markChoice(){
  scene.querySelectorAll('.choice').forEach((node,i)=>node.setAttribute('aria-pressed',choice===[0,1,'tie'][i]))
}
scene.addEventListener('click',event=>{
  const control=event.target.closest('[data-action]')
  if (!control) return
  const action=control.dataset.action
  if (action.startsWith('play')) return play(action.slice(4),control)
  if (action.startsWith('vote')) {
    choice=[0,1,'tie'][Number(action.slice(4))]
    markChoice()
    return
  }
  if (action!=='skip') show(action)
})
for(const id of ['try','again']) get(id).onclick=()=>show('listen')
window.addEventListener('pagehide',stop)
show('intro',false)
