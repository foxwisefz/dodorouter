let choice
function connect() {
  return '<a class="primary" href="https://api.dodorouter.com/users/register">Connect your app →</a>'
}
function onTraceReady() { show('trace') }

function reveal() {
  const [current,next] = samples
  const title = choice==='tie' ? 'No preference. What about the wait?' :
    choice===undefined ? 'Here’s what changed.' :
    pair[choice]===current ? 'You picked the current writer.' : 'You picked the faster storyteller.'
  const price = s => '$'+(s.writing+s.speech).toFixed(3)
  const label = s => labels[pair.indexOf(s)]
  return `<h2>${title}</h2><p>One story · Illustrative results · ${choice===undefined ? "No vote" : choice==="tie" ? "No preference" : "You chose "+labels[choice]}</p>
    <table><thead><tr><th>Writer</th><th>${label(current)} · Current</th><th>${label(next)} · New</th></tr></thead>
    <tbody><tr><td>First audio ready</td><td>${current.ready} s</td><td>${next.ready} s</td></tr>
    <tr><td>Est. list cost</td><td>${price(current)}</td><td>${price(next)}</td></tr>
    <tr><td>Narrator</td><td>Same</td><td>Same</td></tr></tbody></table>
    <p>The new writer had audio ready ${(current.ready-next.ready).toFixed(1)} seconds sooner. Would you make the same choice on ten more stories?</p>
    <small>Illustrative list prices cover writing and narration for this opening. Timing runs from writer dispatch to first available audio and excludes queues and device playback.</small>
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
      <small>Same voice · Wait included · Listen or read both, then choose</small>
      ${pair.map((s,i)=>track(i,'Story '+labels[i],s.text)).join('')}
      <div class="row">${['Prefer A','Prefer B','No preference'].map((text,i)=>button('vote'+i,text,'choice')).join('')}</div>
      <div class="row">${button('reveal','Reveal the writers →','primary')}${get('diagnose') ? '' : button('intro','Hear the original request')}</div>`,
    reveal,
    review:()=>`<h2>Review the change.</h2><p>Storytime / Story writing</p>
      <table><tbody><tr><td>Writer</td><td>Current → New</td></tr>
      <tr><td>Voice &amp; speech settings</td><td>Unchanged</td></tr>
      <tr><td>Provider connection</td><td>Unchanged</td></tr></tbody></table>
      <p>In DodoRouter, review an eligible routing change and apply it only when you’re ready.</p>
      <small>Sample draft · Nothing here changes production.</small>
      <div class="row">${button('ship','Simulate switch','primary')}${button('keep','Keep current writer')}</div>
      <div class="row">${button('reveal','← Results')}</div>`,
    ship:()=>`<h2>New writer selected.</h2><p>Storytime / Story writing · Simulated change</p>
      <p>There’s no production traffic in this demo. In your app, open Change history to see how the new route compares with the previous one.</p>
      <p>Check the number of requests on each side. Did failures rise? Did waiting time or cost change? Check the mix of prompts before deciding why.</p>
      <div class="row">${button('rollback','Simulate rollback')}${connect()}</div>`,
    rollback:()=>`<h2>Current writer restored.</h2><p>Storytime / Story writing · Simulated rollback</p>
      <p>In your app, rolling back a live change creates another entry in Change history. You can review both decisions.</p>
      <div class="row">${connect()}${button('listen','Listen again')}</div>`,
    keep:()=>`<h2>Keep the original.</h2><p>The current writer stays. One story is a starting point. Try another comparison on your own examples.</p>
      <div class="row">${connect()}${button('listen','Listen again')}</div>`
  }
  scene.innerHTML=pages[page]()
  if (get('diagnose')) {
    get('again').hidden=['listen','plan','intro','trace'].includes(page)
    get('diagnose').hidden=['intro','trace'].includes(page)
    get('diagnose').parentElement.hidden=get('diagnose').hidden && get('again').hidden
  }
  if (page==='intro') draw('ask')
  if (page==='listen') {
    pair.forEach((_,i)=>draw(i))
    markChoice()
  }
  if (focus) {
    get('studio').focus({preventScroll:true})
    get('studio').scrollIntoView({block:'start'})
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
for(const id of ['try','again','diagnose']) {
  const link=get(id)
  if (link) link.onclick=event=>{
    event.preventDefault()
    show(id==='diagnose' ? 'intro' : 'listen')
  }
}
window.addEventListener('pagehide',stop)
if(get('diagnose')) {
  show('listen',false)
} else show('intro',false)
