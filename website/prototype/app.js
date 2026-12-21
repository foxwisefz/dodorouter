// Fictional, in-memory workspace. No network or production credentials.
const paths = [
  'M3 3h7v7H3z M14 3h7v7h-7z M3 14h7v7H3z M14 14h7v7h-7z',
  'M3 4h18v13H9l-6 4z M7 9h10 M7 13h6',
  'M9 3h6 M10 3v7L4 20h16l-6-10V3 M8 14h8',
  'M4 19v-6q0-4 4-4h12 M16 5l4 4-4 4 M9 9l9 10'
]
const links = document.querySelectorAll('nav a')
links.forEach((link,i)=>link.insertAdjacentHTML('afterbegin',
  `<svg aria-hidden="true" viewBox="0 0 24 24"><path d="${paths[i]}"/></svg>`))

const models = ['Kimi K3','Kimi K3.1 Pro']
const model = sample => models[samples.indexOf(sample)]
const amount = sample => '$'+(sample.writing+sample.speech).toFixed(3)
const scenario = get('scenario')
const missing = () => scenario.value==='missing'
const expired = () => scenario.value==='expired'
const initial = () => ({run:false,revealed:false,choice:null,testVoice:false,decision:null})
let state = initial()
const switched = () => state.decision==='applied'
const version = () => switched()?18:state.decision==='restored'?19:17
const runReady = () => !expired() && (!missing() || state.testVoice)
const study = () => state.revealed?'results':state.run?'listen':'plan'
const next = () => state.decision?'routing':study()
const nextLabel = () => state.decision?'View routing':state.revealed?'View results':state.run?'Listen blind':'Compare writers'
const link = (page,text,primary=false) => `<a href="#${page}" class="${primary?'primary':''}">${text}</a>`
const actions = (...items) => '<div class="actions">'+items.join('')+'</div>'
const title = (tag,heading) => `<p class="tag">${tag}</p><h1 tabindex="-1">${heading}</h1>`
const line = (name,value,detail='') => `<div class="entry"><span><strong>${name}</strong>${detail?'<small>'+detail+'</small>':''}</span><span>${value}</span></div>`
const source = () => `<a class="entry" href="#trace"><span><strong>The lunchbox train</strong><small>Story writing · ${missing()?'Speech unlinked':'Narration linked'} · 10:42</small></span><span>${missing()?'Unknown':'4.2 s'} ↗<small>First audio</small></span></a>`
const voice = () => missing()?'Ivy · Test voice':'Ivy · Recorded settings'
const baseline = 'Story writing · v17'
const scenes = {
  overview:()=>title('Storytime / Overview','Should we switch writers?')+`
    <p>Try a new writer on a story someone asked for. Listen before you see the names, then decide what to change.</p>
    <div class="feature"><p class="tag">${state.decision?'Decision saved':state.run?'Experiment ready':'From your conversations'}</p>
      <h2>The lunchbox train</h2>
      <p>${state.decision?decisionText():missing()?'We found the writing request. The speech request has no link to this turn.':'The first audio took 4.2 seconds. The writer used 3.3 of them before the narrator had a sentence to read.'}</p>
      ${actions(link(next(),nextLabel()+' →',true),link('trace','Inspect conversation'))}
    </div>
    <div class="row"><h2>Running in Storytime</h2>${link('routing','View routing →')}</div>
    ${line('Story writing',models[Number(switched())],'Wafer · Studio account · v'+version())}
    ${line('Narration','Flash v2.5','ElevenLabs · Story voice'+(expired()?' · Expired':''))}
    <p><small>Prepared audio and illustrative numbers. The named models did not generate these samples.</small></p>`,
  conversations:()=>title('Storytime / Conversations','Conversations')+`
    <div class="card"><div class="row"><h2>Today</h2><small>1 captured story</small></div>${source()}</div>
    ${switched()?'<div class="note">No conversations yet on v18. Check fresh traffic before drawing conclusions.</div>':''}`,
  trace:()=>title('Conversations / Story 014','The lunchbox train')+`
    <blockquote>“${request}”</blockquote>
    <div class="card"><div class="row"><h2>Time to first audio</h2><span class="pill">${missing()?'Incomplete trace':'4.2 s'}</span></div>
      <div class="lane"><b style="flex:33">Writing · 3.3 s</b><b style="flex:9">${missing()?'Unknown':'0.9 s'}</b></div>
      <div class="key"><span>Writer request</span><span>${missing()?'Speech unlinked':'First audio ready'}</span></div>
      <details open><summary>Writing · Kimi K3 · First sentence at 3.3 s</summary><p>Story writing v17 · Wafer / Studio account. The first sentence was available while the writer continued generating.</p></details>
      ${missing()?'<div class="note">No linked speech request. We cannot infer narration timing or voice settings.</div>':'<details><summary>Narration · Flash v2.5 · Audio ready at 4.2 s</summary><p>ElevenLabs / Story voice · Ivy · PCM 24 kHz. Synthesis began at 3.3 s and returned the first audio 0.9 s later.</p></details>'}
      <p><small>Device playback unknown. The app sent no playback acknowledgment.</small></p>
      ${actions(link(next(),nextLabel()+' →',true),link('conversations','All conversations'))}
    </div>${missing()?'':'<article class="feature"><h2>Hear the original wait</h2>'+track('ask','Request and simulated wait',request)+'<p>The chime marks first audio readiness.</p></article>'}`,
  experiments:()=>title('Storytime / Experiments','Experiments')+`
    <div class="card"><div class="row"><h2>Compare experiences</h2><span class="pill">${state.revealed?'Reviewed':state.run?'Ready to listen':'Suggested'}</span></div>
      <p>Can another writer get the story started sooner? Compare two openings with the same request and narrator.</p>
      ${source()}${actions(link(study(),nextLabelForStudy()+' →',true))}</div>`,
  plan:()=>title('Experiments / Compare experiences','One story, two writers')+`
    <p>Run the current writer again alongside the candidate. Keep the prompt, available conversation history and narration fixed.</p>
    <div class="card">${source()}
      ${line('Current writer',models[0],baseline)}
      ${line('Candidate',models[1],'Wafer · Studio account · Same reasoning settings')}
      ${line('Narration',missing()&&!state.testVoice?'Choose voice':voice(),'Flash v2.5 · Story voice · PCM 24 kHz')}
      ${missing()?`<div class="note"><p>No speech link. A test voice compares writing with simulated narration. It cannot recover the original voice.</p>
      <label class="check"><input type="checkbox" id="voice" ${state.testVoice?'checked':''}>Use Ivy as a test voice on both openings</label></div>`:''}
      ${expired()?'<div class="note"><strong>Story voice has expired.</strong><p>Reconnect the assigned ElevenLabs account before starting. No other key will be selected.</p>'+link('routing','Inspect connection →')+'</div>':''}
      ${line('Estimated maximum list cost','$0.10','2 writing requests + 2 narrated openings · 30 seconds each')}
      <p><small>Prepared samples. The prototype costs $0. A real run bills your providers. Production routing stays unchanged.</small></p>
      ${actions('<button class="primary" data-action="confirm" '+(runReady()?'':'disabled')+'>Review run →</button>',link('trace','Inspect source'))}
    </div>`,
  confirm:()=>title('Experiments / Confirm run','Approve the experiment?')+`
    <div class="card">${line('Estimated maximum','$0.10','Illustrative list cost · Original and candidate')}
      ${line('Providers','Wafer + ElevenLabs','Studio account · Story voice')}
      ${line('Production','Unchanged')}
      <p>A real run sends the captured prompt and generated story to the selected providers. This demo plays prepared samples locally.</p>
      ${actions(button('run','Simulate paid run · $0 charged','primary'),link('plan','Cancel'))}</div>`,
  listen:()=>title('Experiments / Blind review','Which story would you keep?')+`
    <p>“${request}”</p><article class="feature">
    <small>One pair · ${voice()} · Includes the wait to first audio</small>
    ${pair.map((s,i)=>track(i,'Story '+labels[i],s.text)).join('')}
    <div class="actions">${['Prefer A','Prefer B','No preference'].map((text,i)=>button('vote'+i,text,'choice')).join('')}</div>
    ${actions(button('reveal','Reveal results →','primary'),link('experiments','Exit review'))}</article>`,
  results:results,
  draft:()=>routeReview(false),
  approve:()=>routeReview(true),
  routing:routing,
  restore:()=>title('Routing / Restore','Restore the previous writer?')+`
    <div class="card">${line('Story writing',models[1]+' → '+models[0],'Restore v17 as v19 · All future story requests')}
      <p>Voice, reasoning and accounts stay the same.</p>
      ${actions(button('undo','Simulate restore','primary'),link('routing','Cancel'))}</div>`
}
function nextLabelForStudy(){
  return state.revealed?'View results':state.run?'Listen blind':'Preview comparison'
}

function results(){
  const [a,b]=samples
  const mine=state.choice
  const verdict=mine===null?'No vote recorded':mine===2?'No preference':'You preferred '+model(pair[mine])
  const row=(label,x,y)=>`<tr><td>${label}</td><td>${x}</td><td>${y}</td></tr>`
  return title('Experiments / The lunchbox train',verdict)+`
    <p>One completed pair · 0 failures · ${mine===null?'Unrated':mine===2?'1 tie':'1 vote for '+labels[mine]}. One story cannot establish a general winner.</p>
    <div class="card">
    <h2>What changed?</h2>
    <table><thead><tr><th>Writer</th>${samples.map(s=>`<th>${labels[pair.indexOf(s)]} · ${model(s)}</th>`).join('')}</tr></thead>
    <tbody>${row('First audio ready',a.ready+' s',b.ready+' s')}
    ${row('Writing', '$'+a.writing,'$'+b.writing)}
    ${row('Narration','$'+a.speech,'$'+b.speech)}
    ${row('List cost per opening',amount(a),amount(b))}</tbody></table>
    <p>The candidate had audio ready 3.6 seconds sooner and cost $0.011 less for this opening.</p>
    <small>Prepared samples, not model benchmarks. Writer dispatch to first playable audio excludes queues and device playback. ${voice()}.</small>
    ${state.decision?actions(link('routing','View decision →',true)):actions(link('draft','Review routing change →',true),button('keep','Keep current writer'))}
    </div>
    <article class="feature"><h2>Listen again</h2>${pair.map((s,i)=>track(i,labels[i]+' · '+model(s),s.text)).join('')}</article>`
}

function routeReview(confirming){
  return title('Routing / Story writing / '+(confirming?'Approval':'Draft'),confirming?'Change production routing?':'Review the proposed change')+`
    <div class="card">
    ${line('Story writing',models[0]+' → '+models[1],'Primary step · v17 → v18')}
    ${line('Wafer / Studio account','Unchanged','Provider connection and reasoning settings')}
    ${line('Narration','Unchanged','Flash v2.5 · Story voice · PCM 24 kHz')}
    <p>Only the writer changes. This affects every future request to Story writing, including stories outside this experiment.</p>
    ${missing()?'<p>The test voice stays in the experiment.</p>':''}
    <div class="note">Evidence from one story. ${state.choice===null?'No vote recorded.':state.choice===2?'You had no preference.':'You preferred '+model(pair[state.choice])+'.'}</div>
    ${confirming?`<label class="check"><input type="checkbox" id="authorize">I reviewed the route and understand which requests would change.</label>
      ${actions('<button disabled class="primary" data-action="apply">Simulate production switch</button>',link('draft','Cancel'))}`:
      actions(link('approve','Continue to approval →',true),button('keep','Keep current writer'))}
    </div>${link('results','← Comparison results')}`
}

function decisionText(){
  return {kept:'You kept Kimi K3. The route stays on v17.',applied:'Kimi K3.1 Pro now serves Story writing in this demo. Check the next conversations before judging the switch.',restored:'You restored Kimi K3. The settings from v17 are now active as v19.'}[state.decision]
}
function routing(){
  return title('Storytime / Routing',state.decision?'Routing decision':'Routing')+`
  ${state.decision?'<p>'+decisionText()+'</p>':''}
  <div class="card"><h2>Storytime</h2>
    ${line('Story writing',models[Number(switched())],'Wafer / Studio account · v'+version())}
    ${line('Narration','Flash v2.5','ElevenLabs / Story voice · '+(expired()?'Expired':'Connected'))}
    ${expired()?'<div class="note">Story voice needs a renewed credential. This demo cannot accept keys. Switch to the linked demo scenario to try a working connection.</div>':''}
    ${switched()?'<p>No new conversations on this version yet. Latency, cost and reliability are still unknown.</p>':''}
    ${actions(link(state.decision?'conversations':next(),state.decision?'View conversations →':nextLabel(),true),switched()?link('restore','Review restore'):state.decision?link('results','View results'):'')}
  </div>`
}

function onTraceReady(){
  stop()
  statusLine.textContent='First audio ready at 4.2 s. Device playback unknown.'
}
function render(){
  stop()
  statusLine.textContent=''
  let page=location.hash.slice(1)
  if (!Object.hasOwn(scenes,page)) page='overview'
  if (page==='restore'&&!switched()) page='routing'
  if (['plan','confirm','listen','results','draft','approve'].includes(page)) {
    if (!state.run) page=page==='confirm'&&runReady()?'confirm':'plan'
    else if (!state.revealed) page='listen'
    else if (!['draft','approve'].includes(page)||state.decision) page='results'
  }
  if (location.hash!=='#'+page) history.replaceState(null,'','#'+page)
  const tab=['trace','conversations'].includes(page)?1:['routing','draft','approve','restore'].includes(page)?3:page==='overview'?0:2
  links.forEach((a,i)=>i===tab?a.setAttribute('aria-current','page'):a.removeAttribute('aria-current'))
  scene.innerHTML=scenes[page]()
  scene.dataset.page=page
  if(get('waveask')) draw('ask')
  if(get('wave0')) pair.forEach((_,i)=>draw(i))
  markVote()
  scene.querySelector('h1').focus({preventScroll:true})
  window.scrollTo(0,0)
}
function markVote(){
  scene.querySelectorAll('.choice').forEach((node,i)=>node.setAttribute('aria-pressed',state.choice===i))
}
scene.addEventListener('change',e=>{
  if(e.target.id==='voice'){
    state.testVoice=e.target.checked
    scene.querySelector('[data-action="confirm"]').disabled=!runReady()
  }
  if(e.target.id==='authorize') scene.querySelector('[data-action="apply"]').disabled=!e.target.checked
})
scene.addEventListener('click',e=>{
  const control=e.target.closest('[data-action]')
  if(!control) return
  const action=control.dataset.action
  if(action.startsWith('play')) return play(action.slice(4),control)
  if(action.startsWith('vote')){
    state.choice=Number(action.slice(4))
    return markVote()
  }
  if(action==='confirm'&&runReady()) location.hash='confirm'
  if(action==='run'&&runReady()){
    state.run=true
    location.hash='listen'
  }
  if(action==='reveal'){
    state.revealed=true
    location.hash='results'
  }
  if(action==='keep'||action==='undo'||(action==='apply'&&get('authorize')?.checked)){
    state.decision={keep:'kept',undo:'restored',apply:'applied'}[action]
    location.hash='routing'
  }
})
function reset(){
  state=initial()
  history.replaceState(null,'','#overview')
  render()
}
scenario.onchange=reset
get('reset').onclick=reset
window.addEventListener('pagehide',stop)
window.addEventListener('hashchange',render)
render()
